#!/usr/bin/env bash
# fm-copy-sweep.sh - find, size and remove provably stale nested task copies, and
# wake once when the bytes they hold pass a budget or when a nested copy sits
# inside a live task's copy.
#
# Usage:
#   fm-copy-sweep.sh                report every nested copy; its containment proof may add Git objects but changes no refs, worktrees or copies
#   fm-copy-sweep.sh --apply        also remove proven copies through their supported route
#   fm-copy-sweep.sh check          the watcher's periodic entry (report only)
#   fm-copy-sweep.sh arm            bind `check` to the existing watcher cadence
#   fm-copy-sweep.sh disarm         remove that binding and the record (budgets and live copies)
#   fm-copy-sweep.sh --help
#
# Hourly hygiene job, one line (bounded by the process budget, never forced):
#   bin/fm-proc-budget.sh -- bin/fm-copy-sweep.sh --apply
#
# What it sweeps. A nested copy is a worktree that a pool slot's clone, or a
# project clone under a local Firstmate home (this home and every home
# data/secondmates.md registers locally), has registered strictly inside its own
# directory, such as <clone>/.claude/worktrees/<name>. `git -C <clone> worktree
# list --porcelain` is the only enumeration. Pool slots come from each
# <treehouse root>/<pool>/treehouse-state.json, so the sweep reads the pool and
# never asks Treehouse to change it. The whole-slot reaper (`treehouse prune`)
# works on slots and cannot see these copies; this script does not touch slots.
#
# Classes. Each copy gets the first class that applies, in this order:
#   ORPHAN-NO-RECORD   nothing can explain it or prove it: the directory is gone,
#                      is no worktree root of that clone, or its git or lock state
#                      cannot be read. Never touched; `git worktree prune` and
#                      the owner are the repair.
#   HELD-LOCKED        a worktree lock or driver-retention receipt protects it.
#                      A lock that is not Vernant's exact creation-lock format,
#                      or whose launcher may still be alive, stays here, as does
#                      a Vernant-locked copy whose clone has no closeout driver
#                      or no usable interpreter for it: the closeout driver is
#                      the only supported release and this sweep never unlocks
#                      by hand. A REAPABLE-DRIVER copy whose driver plan refuses
#                      it in --apply joins this class, with the driver's own
#                      reason as its reason. A prior execute's receipt protects
#                      even a copy the driver unlocked but could not remove.
#   HELD-LIVE-TASK     an active task record in any local home names it (or a
#                      path inside or around it, except a registered secondmate's
#                      own home chain), a process has its working directory
#                      inside it, it holds this home or this process, or the
#                      records or the process table cannot be read. A project
#                      clone under a registered secondmate home is judged as that
#                      home would judge it (FM_HOME set to that home): the lane's
#                      own records apply, its secondmate record in the root home
#                      is its home chain, and a lane whose records cannot be read
#                      holds all of its copies.
#   HELD-DIRTY         git status shows any change or untracked file, an
#                      operation (rebase, merge, cherry-pick, revert, bisect) is
#                      in progress, it is not locked and holds an ignored file
#                      that exists nowhere else (the teardown library's rule; a
#                      locked copy's are preserved before its release), its
#                      clone's registered copies cannot be listed, or
#                      another registered copy with an existing directory is
#                      inside it:
#                      a plain `git worktree remove` of the outer copy would
#                      delete that inner copy and whatever it holds, and git
#                      status cannot see it when `.claude/worktrees/` is ignored.
#   HELD-UNPUSHED      its HEAD's content is not proved in the default branch.
#                      A commit that a remote branch holds is not proved: a
#                      branch can also be deleted on the forge after its pull
#                      request was closed unmerged, and the next fetch --prune
#                      drops its ref.
#   WAITING            it passes every REAPABLE-DRIVER proof, but its waiting
#                      record (see below) holds a different fingerprint of its
#                      preservable ignored content and regenerable directories:
#                      that content is still
#                      changing, so the copy is not idle. It gets no new preserve
#                      and no driver call, and each run reports it with the reason,
#                      until a run sees the same fingerprint as the run before.
#   DEFERRED           --apply's otherwise qualifying locked copy after the
#                      per-run locked release cap is reached, eligible next run.
#   REAPABLE-PROVEN    clean, its content already in the default branch
#                      (bin/fm-task-copy-lib.sh's landed rule, the one
#                      bin/fm-teardown.sh uses), no process inside, no record.
#   REAPABLE-DRIVER    a clean worktree root, no active record, no process
#                      inside, its tree content proved in the default branch,
#                      plus Vernant's exact
#                      creation lock whose launcher pid is not running. A live
#                      pid always holds the copy, including a recycled pid;
#                      its start age and lock mtime are diagnostic only.
#                      Only Vernant's closeout driver releases it, and --apply
#                      first asks that driver for its plan.
#   PENDING-DRIVER    report/check's name for that local-proof candidate:
#                      the driver has not been asked, so removability is not
#                      proved. Report/check never call the closeout driver.
# The attended recorded-bundle exception in bin/fm-teardown.sh's header does
# not apply here: a bundle-only copy remains HELD-UNPUSHED.
# HELD-LOCKED distinguishes lock/release custody from ordinary live ownership:
# a retained execute cannot be bypassed merely because the lock is now absent.
# Independently of class and byte budgets, one HELD-LIVE-TASK report line names
# every nested copy on disk strictly inside a ship/scout record's current or prior
# copy, where that copy is the registering clone itself (a pool slot) or lies
# inside it, with its absolute path, owning task, and age in seconds from the
# lock mtime (source=lock) or, when unlocked, the directory mtime
# (source=directory). A lock state that cannot be read, such as
# a probe cut by `check`'s time bound, reads source=unknown and age=unknown, never
# the directory of a copy that may be locked. A record's presence means it is
# still in custody; teardown removes closed records. This check only reports,
# including locked copies, and never releases anything. Only the report, a run
# with no flag, prints the whole line. `check` and `--apply` put one bounded part
# of it in their one aggregated wake, even below the byte budget: the count, five
# copies in all (new copies first, then the oldest), and a pointer to the no-flag
# run. A copy with no live owning record is left to the existing reap path.
#
# --apply removes the REAPABLE-PROVEN and REAPABLE-DRIVER copies, one at a time,
# deepest path first. FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT (default 5; a positive
# decimal integer, invalid or non-positive values become 5) caps the locked
# release slots used per run. Once the driver's execute has run for a copy, that
# copy uses one slot, unless afterwards the copy is provably untouched: still
# present and registered, the same copy, holding the same creation-lock bytes.
# Registration enumeration must succeed, even if a failed listing printed the copy.
# So a full release uses a slot, and so does an execute that reports success but
# leaves the copy present or registered, a failure after a partial release, an
# archived-tree retention, or any outcome the sweep cannot prove untouched. A
# refused plan, a failed preservation and a failed reproof run no execute and
# use no slot, and neither does an execute refusal (such as
# cleanup_skipped_live_or_unknown) after which the copy is provably untouched;
# the walk goes on to the next copy. Once the slots are used, the remaining
# qualifying locked copies are DEFERRED (per-run cap), never HELD, get no driver
# call or preserve, and are eligible again on the next run.
# The cap does not apply to unlocked removal. Review the first batch's records before running
# the sweep unattended.
#
# This sweep is a fallback, not the systemic lock-lifecycle fix. That fix
# belongs to Vernant, which owns the lock format, and is not built yet. Two
# proposed Vernant follow-ups would replace this fallback: vernant-lock-lease
# (the lock records its owner and a heartbeat, a dead owner expires it, and the
# pool's own lifecycle reclaims the copy) and vernant-commits-remote-before-lock
# (a copy's commits are on a remote before its lock is taken). Neither exists
# today, so the sweep keeps its own ownership, cleanliness and landed-content
# proofs; a squash-content proof never bypasses the driver's release verdict.
# A process appearing between the last process scan and execute is covered only
# by the closeout script's own liveness check; the sweep cannot close that race.
# Every ownership, process, cleanliness and landed-content proof is re-read
# after the driver plan and after preservation, immediately before execution;
# HEAD and the complete lock's SHA-256 must still match what the plan saw,
# the copy's preservable ignored content must still match this run's preserve,
# or the earlier preserve a run reused, and that content with the copy's regenerable
# directories must still match what it was before preservation. A mismatch runs no execute, uses no slot
# and takes the reproof-failure route.
# The regenerable class is this closed list of directory names, matched by name at
# any depth inside a proven copy: node_modules, .venv, venv, __pycache__,
# .pytest_cache, .mypy_cache, .ruff_cache, .next, .turbo, .cache. Those directories
# are rebuilt from tracked lockfiles and sources, so a release removes them with
# the copy and never preserves them. They stay in every activity fingerprint, so a
# write inside one still stops a release and keeps a copy WAITING. The class never
# proves a copy releasable, and a held copy stays held exactly as before. A report row of a proven
# copy names its regenerable bytes, and the report's "regenerable:" line totals them.
# An unlocked copy first preserves every other ignored entry, including the teardown
# owner's existing disposable cache/scratch/log/generated machinery, through its
# SHA256SUMS storage contract. Unique non-cache ignored files still hold it.
# After custody and HEAD are rechecked, the actual preserved tree fingerprint
# must equal the source fingerprint, and the copy's ignored content with its
# regenerable directories must equal what it was before preservation, before plain
# `git worktree remove` from the parent clone; no forced removal is introduced.
# Missing, unreadable or differing preservation or content, a refused removal, or a
# copy no longer proven after preservation leaves the copy and discards this run's
# preserve while that same copy still holds every preserved original unchanged, so a
# repeated failure adds no preserve. A preserve whose original is gone or changed stays.
# A locked copy first gets the closeout driver's plan, run from that clone without
# --execute-cleanup and before ignored payload is copied or hashed. The plan must exit
# 0 AND say allowed: its whole answer is one JSON document whose "allowed" is the
# boolean true. A non-zero exit, an empty, malformed or verdictless answer, text
# that only mentions allowed=true (a bare allowed=true included), any other
# value, or a timeout holds the copy as HELD-LOCKED with the driver's own words
# (its own "reason" first when the answer is one JSON document that has one, then
# the first 600 characters, on one line), copies nothing, and is not a failure.
# So does an allowed plan whose document reports ignored_payload_disposition=
# archive_then_retain_tree: the driver archives a tree's unique ignored files and
# then keeps the tree, so the sweep neither preserves them nor executes the driver.
# The timeout is deliberate (FM_COPY_SWEEP_PLAN_TIMEOUT seconds, 120 by default):
# the owner's rule holds a copy whose plan does not answer. The plan runs as a
# process group of its own and the timeout kills that whole group, so neither the
# driver nor anything it started outlives the sweep. A copy whose plan allows it
# has its ignored entries, other than the regenerable class, preserved by the
# teardown library's own preservation,
# then released and removed by the driver as bin/fm-teardown.sh does it.
# Preserved entries land in
# data/copy-sweep/<run-stamp>-<HEAD>/nested-copy-preserved/<sha256 of the path>/files
# (the library's manifest beside them in meta/),
# so a new copy at the same path and HEAD never replaces earlier preserved bytes.
# Before executing the driver, a durable receipt under
# data/copy-sweep/retained/<sha256 of the path> protects the copy from later
# removal, even when the driver releases its lock but removal fails. Only a
# successful, verified removal clears that receipt. A receipt records the lock's
# SHA-256, the copy's path and the copy's identity (the inode and birth time of its
# own .git file) and retains that same copy while its lock matches, or while it has
# no lock (the driver may have released it); the sweep never clears one to retry a
# copy, except as below for a refusal the driver names temporary. A receipt whose path is gone, whose path now holds a different copy, whose
# copy now has a different lock, or that records no hash or identity is stale:
# classification ignores it, report mode leaves it, and --apply removes it and
# lists RECEIPT-CLEARED. bin/fm-teardown.sh writes the same receipt, in a complete
# form with more lines after the first four, as soon as the driver keeps an own
# nested copy of a task (bin/fm-teardown-nested-lib.sh owns the fields); the sweep
# holds that copy by the same rules and shows only the fourth line as its reason. A
# receipt that is not a regular readable file holds its copy as well.
# Exit 3 with cleanup_ignored_payload_archived_tree_retained is KEPT, not FAILED:
# the run exits 0 and later runs neither preserve nor execute that copy again.
# Exit 3 whose one JSON document refuses with cleanup_lease_conflict or
# cleanup_skipped_live_or_unknown, which the driver names temporary, while the same
# copy still holds exactly the lock bytes the plan saw, released nothing: the run
# exits 1 with the driver's words, removes the receipt and discards the preserve
# directory this run built, so the next run plans, preserves and executes that copy
# again without adding a second preserve. Such a refusal after the lock changed or
# went is a partial release and is retained like any other failure, with its
# preserve. A proof that fails after preservation writes no receipt and discards
# this run's preserve the same way, and only while the same copy still holds the
# plan's lock bytes. Either way the preserve is discarded only while every
# preserved file, symlink, FIFO and directory is still in the copy with the same
# bytes or target; when any original is missing, different or cannot be compared, or the
# copy's identity or lock changed, the preserve stays and is the copy's latest
# preserve. Its fingerprint and the fingerprint of the copy's current preservable
# ignored content and regenerable directories (each the SHA-256 over the path, type
# and bytes or link target of every file, symlink and FIFO; a socket, which
# preservation never copies, is skipped) go to a waiting record under
# data/copy-sweep/waiting/<sha256 of the path>, beside the receipts. A content
# check just before execute that finds a mismatch but keeps no preserve of this
# run, as when only new content appeared, records the copy's current fingerprint
# the same way, with the fingerprint of the latest preserve an earlier record
# names. The copy is never held for it: each later run that finds a different content fingerprint
# classes it WAITING and --apply records the new one, and the first run that finds
# the same fingerprint as the run before plans and executes the copy as usual,
# preserving it once only when that content differs from the latest preserve. A
# successful removal clears the record; --apply silently removes a record whose
# copy is gone or is a different copy. A preserve from an earlier run is never
# removed or replaced.
# Other execution failures exit 1, record the driver's text, and retain the copy.
# Never a force flag, hand unlock, lock-file write, recursive deletion of a copy,
# or Treehouse call. Only the preservation library cleans its own staging data;
# the sweep removes only its own run's preserve, as above.
# The sweep prints its own REFUSED line: preservation failure ends in a human-only
# question, changed proofs identify what no longer holds, and an execution refusal
# ends in the driver's own words. None names a completing
# command, because the release id is no teardown task id and bin/fm-teardown.sh
# would reject a command built from it. Each REMOVED line reports "copy X GiB,
# preserved Y GiB, net freed Z GiB" (the copy's size less the bytes it preserved;
# a size that was not measured shows "-" and "unmeasured"). A copy released
# without a new preserve, because its content equals its latest preserve, shows
# "preserved - GiB (preserved in an earlier run)" and an unmeasured net freed, and
# its log line records preserved_kib=-. One final accounting
# line says "copies=<original total> GiB=<original measured total> reaped=<n>
# freed=<measured net GiB>"; a separate sizes line discloses unmeasured copies,
# so GiB/freed are lower bounds when sizing was skipped.
# Each removal appends one line to data/copy-sweep.log (append-only).
# An outer copy whose inner copy was removed in the same run is removed by the
# next run. Report mode reads the cache, receipts and waiting records and writes
# no file of its own;
# `check` writes only the size cache and the record (budgets and live copies).
# Report, check and --apply prove content by the same merge-tree rule
# (fm_task_copy_content_in_resolved), so on the same refs a report line predicts
# what --apply decides. That rule can add Git objects to the object store; it moves
# no ref and touches no worktree.
# Only the landed proof in --apply mode fetches the default branch (as the
# teardown rule does), once per clone per run; report and check use the refs
# already present, which can only hold a copy back, never release one.
#
# Sizes. One `nice -n 20 du -sk` runs at a time, never in parallel. Each size is
# cached in state/copy-sweep.sizes by copy path and the copy's mtime and reused
# until that mtime changes or the entry is older than cache-max-age (a copy's
# root mtime does not move when a deep file grows). A copy nested in another copy
# is subtracted from its enclosing copy so no byte is counted twice.
# While the 1-minute load average exceeds load-limit (default 90), or cannot be
# read, no du runs: the listing, the classes and --apply still run, only fresh
# cached sizes are used, and a report or --apply run prints one line, "scan
# skipped: load N above limit M". --apply and `check` also record it, `check`
# stays quiet, and either raises one wake once 6 runs in a row have skipped. A
# `check` cut by its time bound counts at most once per `interval` toward that
# count, measured from the last time the count advanced, so a check that is cut
# and skipped on every poll still reaches the wake after 6 intervals.
#
# Budgets. config/copy-budget (docs/configuration.md owns the format) holds a
# GiB budget per pool root and per container (a pool slot, or a Firstmate home).
# Built-in defaults apply when the file or a line is absent. A budget is over
# when the measured bytes of its nested copies exceed it. A scan cut short
# (check's time bound) still counts what it measured, so an unmeasured copy can
# only delay a wake, never invent one. The run raises exactly ONE wake for the
# budgets that just went over - budget, total, and the five largest copies with
# their class - and none again while the same budget stays over. A budget that
# drops under and goes over again wakes again. state/copy-sweep.record holds that
# memory; --apply raises the wake itself through the wake queue, `check` prints
# the line and the watcher turns it into the same `check:` wake.
#
# The live-copy fact wakes once when a copy joins the named set, not once per poll,
# and a copy leaving it is silent. state/copy-sweep.record keeps that set beside
# the budget memory, so an unchanged set stays silent in `check` and `--apply`
# while every report still prints it. A cut scan keeps a recorded path because
# it cannot prove it gone.
#
# `arm` writes state/copy-sweep.check.sh and binds its bytes with
# fm-check-register.sh, so the existing watcher runs `check` on its normal
# FM_CHECK_INTERVAL cadence, at most once per `interval` seconds of scanning;
# no extra daemon or scheduler is installed. `check` never removes anything. The
# watcher kills a check that outlives FM_CHECK_TIMEOUT and keeps nothing, so
# `check` bounds its whole run by that timeout minus five seconds. It scans each
# clone as it finds it and stops looking for clones once that time is spent, so
# on a host with many clones it covers the first clones it reaches and a later
# poll starts from the same place: partial coverage. The size cache saves only
# du time, so a poll that du holds up reaches a little further each time; once
# sizes are cached the time goes to finding and listing clones, which the cache
# does not skip, and a poll bound that way stops at the same clone every time.
# Home project clones come after the pool clones, so such a check may never
# reach them. A cut run writes no completed-scan mark, its wake names
# only what it measured, every budget the record holds as over keeps its place in
# it because a cut scan cannot prove any budget back under (only a complete run
# clears one), and it keeps the still-fresh cached sizes of the copies it never
# reached. Each du runs under the time left and is cut when it cannot finish, and
# `check` classifies only the copies it names in a wake (the rest read
# UNCLASSIFIED). Every git, lsof, find, readlink and file read of those
# classifications runs under the time left too, so a copy whose classification
# cannot finish reads UNCLASSIFIED.
# The bound holds to within the work of one clone. The hourly `--apply` run has
# no time bound, is the only run certain to cover every clone, and warms the
# cache for large copies.
#
# Exit status: 0 done, 1 a removal or write failed, 2 bad call or bad config.
# tests/fm-copy-sweep.test.sh is the regression entry point.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA_DIR="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
TREEHOUSE_ROOT="${FM_COPY_SWEEP_TREEHOUSE_ROOT:-$HOME/.treehouse}"
CHECK_ID='copy-sweep'
CHECK_SHIM="$STATE/$CHECK_ID.check.sh"
CHECK_TRUST="$STATE/$CHECK_ID.check-trust"
RECORD="$STATE/$CHECK_ID.record"
SIZE_CACHE="$STATE/$CHECK_ID.sizes"
SWEEP_LOCK="$STATE/.$CHECK_ID.lock"
REMOVAL_LOG="$DATA_DIR/$CHECK_ID.log"
RECORD_SCHEMA_LINE=$'schema\tfm-copy-sweep-v1'
REGISTER_BIN="$SCRIPT_DIR/fm-check-register.sh"
PROC_BUDGET_BIN="$SCRIPT_DIR/fm-proc-budget.sh"
MAX_LINE=1600

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-task-copy-lib.sh
. "$SCRIPT_DIR/fm-task-copy-lib.sh"
# shellcheck source=bin/fm-refuse-lib.sh
. "$SCRIPT_DIR/fm-refuse-lib.sh"
# shellcheck source=bin/fm-teardown-nested-lib.sh
. "$SCRIPT_DIR/fm-teardown-nested-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"
}

fail() {
  printf 'fm-copy-sweep: %s\n' "$1" >&2
  exit "${2:-1}"
}

now_epoch() {
  case "${FM_COPY_SWEEP_NOW:-}" in
    ''|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_COPY_SWEEP_NOW" ;;
  esac
}

file_mtime() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

gib_to_kib() {  # <GiB, may be decimal>
  awk -v g="$1" 'BEGIN { printf "%.0f\n", g * 1048576 }'
}

kib_to_gib() {  # <KiB>
  awk -v k="$1" 'BEGIN { printf "%.2f", k / 1048576 }'
}

# --- configuration -----------------------------------------------------------

LOAD_LIMIT=90
DEFAULT_POOL_GIB=60
DEFAULT_CONTAINER_GIB=20
SCAN_INTERVAL=3600
CACHE_MAX_AGE=86400
POOL_BUDGETS=
CONTAINER_BUDGETS=
CONFIG_ERROR=

valid_number() {  # <value> [allow-decimal]
  [[ $1 =~ ^[0-9]+$ ]] && return 0
  [ "${2:-}" = decimal ] && [[ $1 =~ ^[0-9]+\.[0-9]+$ ]]
}

valid_gib() {
  [ "$1" = off ] || valid_number "$1" decimal
}

# Reads config/copy-budget. Returns 1 with CONFIG_ERROR set for a malformed file.
load_config() {
  local file=$CONFIG_DIR/copy-budget line key a b extra n=0
  CONFIG_ERROR=
  [ -e "$file" ] || [ -L "$file" ] || return 0
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    CONFIG_ERROR="config/copy-budget is not a regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%%#*}
    key='' a='' b='' extra=''
    read -r key a b extra <<< "$line"
    [ -n "$key" ] || continue
    if [ -n "$extra" ]; then
      CONFIG_ERROR="config/copy-budget line $n has too many fields"
      return 1
    fi
    case "$key" in
      default-pool)
        if [ -n "$a" ] && [ -z "$b" ] && valid_gib "$a"; then DEFAULT_POOL_GIB=$a
        else CONFIG_ERROR="config/copy-budget line $n: default-pool wants one GiB value or off"; return 1; fi ;;
      default-container)
        if [ -n "$a" ] && [ -z "$b" ] && valid_gib "$a"; then DEFAULT_CONTAINER_GIB=$a
        else CONFIG_ERROR="config/copy-budget line $n: default-container wants one GiB value or off"; return 1; fi ;;
      load-limit)
        if [ -n "$a" ] && [ -z "$b" ] && valid_number "$a" decimal; then LOAD_LIMIT=$a
        else CONFIG_ERROR="config/copy-budget line $n: load-limit wants one number"; return 1; fi ;;
      interval)
        if [ -n "$a" ] && [ -z "$b" ] && valid_number "$a"; then SCAN_INTERVAL=$a
        else CONFIG_ERROR="config/copy-budget line $n: interval wants whole seconds"; return 1; fi ;;
      cache-max-age)
        if [ -n "$a" ] && [ -z "$b" ] && valid_number "$a"; then CACHE_MAX_AGE=$a
        else CONFIG_ERROR="config/copy-budget line $n: cache-max-age wants whole seconds"; return 1; fi ;;
      pool)
        if [ -n "$a" ] && [ -n "$b" ] && valid_gib "$b"; then POOL_BUDGETS="$POOL_BUDGETS$a"$'\t'"$b"$'\n'
        else CONFIG_ERROR="config/copy-budget line $n: pool wants a pool name or path and a GiB value or off"; return 1; fi ;;
      container)
        case "$a" in
          /*) ;;
          *) CONFIG_ERROR="config/copy-budget line $n: container wants an absolute path"; return 1 ;;
        esac
        if [ -n "$b" ] && valid_gib "$b"; then CONTAINER_BUDGETS="$CONTAINER_BUDGETS$a"$'\t'"$b"$'\n'
        else CONFIG_ERROR="config/copy-budget line $n: container wants a path and a GiB value or off"; return 1; fi ;;
      *)
        CONFIG_ERROR="config/copy-budget line $n: unknown key '$key'"
        return 1 ;;
    esac
  done < "$file"
}

# Prints the budget in GiB (or off) for pool <path> or container <path>.
budget_gib_for() {  # pool|container <path>
  local kind=$1 key=$2 table name value found=
  if [ "$kind" = pool ]; then table=$POOL_BUDGETS; else table=$CONTAINER_BUDGETS; fi
  while IFS=$'\t' read -r name value; do
    [ -n "$name" ] || continue
    if [ "$name" = "$key" ] || { [ "$kind" = pool ] && [ "$name" = "${key##*/}" ]; }; then
      found=$value
    fi
  done <<< "$table"
  if [ -n "$found" ]; then
    printf '%s\n' "$found"
  elif [ "$kind" = pool ]; then
    printf '%s\n' "$DEFAULT_POOL_GIB"
  else
    printf '%s\n' "$DEFAULT_CONTAINER_GIB"
  fi
}

# --- load guard --------------------------------------------------------------

load_average() {
  local out v
  out=$(uptime 2>/dev/null) || return 1
  v=$(printf '%s\n' "$out" | sed -n 's/.*load averages\{0,1\}:[[:space:]]*\([0-9][0-9]*\(\.[0-9][0-9]*\)\{0,1\}\).*/\1/p')
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# Returns 0 when du may run; 1 with SKIP_LINE set when it may not.
SKIP_LINE=
load_allows_sizing() {
  local load
  SKIP_LINE=
  if ! load=$(load_average); then
    SKIP_LINE="scan skipped: load cannot be read, limit $LOAD_LIMIT"
    return 1
  fi
  if awk -v l="$load" -v m="$LOAD_LIMIT" 'BEGIN { exit !(l > m) }'; then
    SKIP_LINE="scan skipped: load $load above limit $LOAD_LIMIT"
    return 1
  fi
}

# --- enumeration -------------------------------------------------------------

# One "pool<TAB>container<TAB>clone" line per clone to inspect.
CLONES=
NOTES=
SCAN_MODE=
ROWS=

add_note() {
  NOTES="$NOTES$1"$'\n'
}

clone_seen() {  # <canonical-clone>
  printf '%s' "$CLONES" | awk -F '\t' -v c="$1" '$3 == c { found = 1 } END { exit !found }'
}

# True, with SCAN_CUT set, once check's time bound is spent. A run with no
# deadline never is.
scan_out_of_time() {
  [ "$SCAN_DEADLINE" -gt 0 ] && [ "$(date +%s)" -ge "$SCAN_DEADLINE" ] || return 1
  SCAN_CUT=1
}

# Records one clone and scans it at once, so a check that runs out of time has
# measured every clone it reached.
emit_clone() {  # <pool> <container> <clone>
  CLONES="$CLONES$1"$'\t'"$2"$'\t'"$3"$'\n'
  scan_clone "$1" "$2" "$3" </dev/null
}

# Read the same local task records as classification, once per run rather than
# once per nested copy. Secondmate homes are not task copies.
LIVE_TASK_COPIES=
read_live_task_copies() {
  local state_dir meta kind field path line
  local -a rec_lines=()
  LIVE_TASK_COPIES=
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for meta in "$state_dir"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      scan_out_of_time && return
      kind=$(fm_meta_get "$meta" kind)
      case "${kind:-ship}" in ship|scout) ;; *) continue ;; esac
      # Pure-bash read, no process substitution per record (bin/fm-task-copy-lib.sh).
      fm_task_copy_record_paths_to "$meta"
      rec_lines=(${FM_TASK_COPY_RECORD_PATHS[@]+"${FM_TASK_COPY_RECORD_PATHS[@]}"})
      for line in ${rec_lines[@]+"${rec_lines[@]}"}; do
        field=${line%% *}
        case "$field" in worktree|prior_worktree) ;; *) continue ;; esac
        path=$(fm_task_copy_canonical_dir "${line#* }") || continue
        LIVE_TASK_COPIES="$LIVE_TASK_COPIES$path"$'\t'"${meta##*/}"$'\n'
      done
    done
  done
}

enumerate_clones() {
  local state pool_dir path clone state_dir home entry top
  local -a state_dirs
  CLONES=
  NOTES=
  fm_local_firstmate_state_dirs "$STATE" tolerant
  for entry in ${FM_LOCAL_FIRSTMATE_SKIPPED[@]+"${FM_LOCAL_FIRSTMATE_SKIPPED[@]}"}; do
    add_note "a local home was not read: $entry"
  done
  read_live_task_copies
  state_dirs=("${FM_LOCAL_FIRSTMATE_STATES[@]}")
  for state in "$TREEHOUSE_ROOT"/*/treehouse-state.json; do
    [ -f "$state" ] && [ ! -L "$state" ] || continue
    pool_dir=$(fm_task_copy_canonical_dir "${state%/*}") || continue
    if ! command -v jq >/dev/null 2>&1; then
      add_note "pool $pool_dir was not read: jq is not installed"
      continue
    fi
    if ! entry=$(jq -r '.worktrees[]? | .path // empty' "$state" 2>/dev/null); then
      add_note "pool $pool_dir was not read: its Treehouse state cannot be parsed"
      continue
    fi
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      scan_out_of_time && break 2
      clone=$(fm_task_copy_canonical_dir "$path") || continue
      case "$clone" in "$pool_dir"/*) ;; *) continue ;; esac
      git -C "$clone" rev-parse --git-dir >/dev/null 2>&1 || continue
      clone_seen "$clone" && continue
      emit_clone "$pool_dir" "$clone" "$clone"
    done <<< "$entry"
  done
  for state_dir in "${state_dirs[@]}"; do
    home=$(fm_task_copy_canonical_dir "${state_dir%/*}") || continue
    for path in "$home"/projects/*; do
      [ -d "$path" ] || continue
      scan_out_of_time && break 2
      clone=$(fm_task_copy_canonical_dir "$path") || continue
      top=$(git -C "$clone" rev-parse --show-toplevel 2>/dev/null) || continue
      [ "$(fm_task_copy_canonical_dir "$top")" = "$clone" ] || continue
      clone_seen "$clone" && continue
      emit_clone - "$home" "$clone"
    done
  done
}

# Sets FM_TASK_COPY_NESTED to the registered worktrees strictly inside <clone>,
# and on failure FM_TASK_COPY_UNREADABLE_REGISTRATION to the registration that
# could not be read, if any; bin/fm-task-copy-lib.sh owns the enumeration.
list_nested() {  # <clone>
  fm_task_copy_read_registered_nested "$1"
}

# --- bounded commands --------------------------------------------------------

SCAN_DEADLINE=0
CLASSIFY_BOUNDED=0

# Runs an external command under the time check's scan has left: status 124 when
# that time is spent or runs out. A plain call when the run has no deadline.
run_before_deadline() {  # <command> [args...]
  local remaining bin
  if [ "$SCAN_DEADLINE" -le 0 ]; then
    command "$@"
    return
  fi
  remaining=$((SCAN_DEADLINE - $(date +%s)))
  [ "$remaining" -ge 1 ] || return 124
  bin=$(type -P "$1") || return 127
  shift
  fm_run_timed "$remaining" "$bin" "$@"
}

# Runs an external command under the time left while check classifies.
bounded() {  # <command> [args...]
  if [ "$CLASSIFY_BOUNDED" = 1 ]; then run_before_deadline "$@"; else command "$@"; fi
}

# While check classifies, every git and lsof call, including the ones the sourced
# libraries make, runs under the time left.
git() { bounded git "$@"; }

lsof() { bounded lsof "$@"; }

find() { bounded find "$@"; }

# --- process table -----------------------------------------------------------

PROC_PIDS=()
PROC_CWDS=()
PROC_COUNT=0
PROC_OK=1

# Parallel pid and decoded-cwd arrays from a bounded system-wide cwd scan,
# so tabs and newlines in a decoded lsof name cannot split or truncate records.
scan_processes() {
  local out line name pid=
  PROC_PIDS=()
  PROC_CWDS=()
  PROC_COUNT=0
  PROC_OK=1
  if ! out=$(lsof -a -d cwd -Fpn 2>/dev/null); then
    PROC_OK=0
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      p*) pid=${line#p} ;;
      n*)
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        fm_lsof_name_to name "${line#n}"
        if [ "$pid" != "$$" ]; then
          PROC_PIDS[PROC_COUNT]=$pid
          PROC_CWDS[PROC_COUNT]=$name
          PROC_COUNT=$((PROC_COUNT + 1))
        fi
        ;;
    esac
  done <<< "$out"
}

# Prints the first pid whose cwd is the copy or inside it.
process_inside() {  # <copy>
  local copy=$1 i=0 cwd
  while [ "$i" -lt "$PROC_COUNT" ]; do
    cwd=${PROC_CWDS[i]}
    case "$cwd" in
      "$copy"|"$copy"/*)
        printf '%s\n' "${PROC_PIDS[i]}"
        return 0
        ;;
    esac
    i=$((i + 1))
  done
}

# --- classification ----------------------------------------------------------

CLASS=
REASON=
APPLY=0
REMOVING=0

CLONE_KEYS=()
CLONE_COMMON=()
CLONE_DEFAULT_READ=()
CLONE_DEFAULT_REF=()
CLONE_DEFAULT_COMMIT=()
CLONE_DEFAULT_TREE=()
CLONE_MERGE_DRIVERS=()
CLONE_DEFAULT_UNASKED=()
CLONE_I=0

# Every copy is a registered worktree of its clone and shares the clone's Git
# directory and refs, so what is the clone's is read once per clone per run.
# Sets CLONE_I to <clone>'s row of the CLONE_* arrays, adding an empty row.
clone_row() {  # <clone>
  CLONE_I=0
  while [ "$CLONE_I" -lt "${#CLONE_KEYS[@]}" ] && [ "${CLONE_KEYS[CLONE_I]}" != "$1" ]; do
    CLONE_I=$((CLONE_I + 1))
  done
  [ "$CLONE_I" -lt "${#CLONE_KEYS[@]}" ] && return 0
  CLONE_KEYS[CLONE_I]=$1
  CLONE_COMMON[CLONE_I]=
  CLONE_DEFAULT_READ[CLONE_I]=0
  CLONE_DEFAULT_REF[CLONE_I]=
  CLONE_DEFAULT_COMMIT[CLONE_I]=
  CLONE_DEFAULT_TREE[CLONE_I]=
  CLONE_MERGE_DRIVERS[CLONE_I]=
  CLONE_DEFAULT_UNASKED[CLONE_I]=
}

# True when <copy> shares <clone>'s Git common directory, the clone's read once.
same_repository() {  # <copy> <clone>
  clone_row "$2"
  if [ -z "${CLONE_COMMON[CLONE_I]}" ]; then
    CLONE_COMMON[CLONE_I]=$(fm_task_copy_common_dir "$2") || {
      CLONE_COMMON[CLONE_I]=
      return 1
    }
  fi
  fm_task_copy_same_repository "$1" "$2" "${CLONE_COMMON[CLONE_I]}"
}

# True when the copy's content is already in the default branch, by the one
# merge-tree rule of bin/fm-task-copy-lib.sh. The default branch, its commit and
# tree and the merge driver keys are resolved, and with --apply fetched, once per
# clone per run; the others read the refs that are already here. While removals
# run (REMOVING), every proof reads the commit that branch names now, so a ref
# moved during the run never releases a copy by its old commit.
content_in_default() {  # <copy> <clone>
  local fetch=no-fetch resolved
  clone_row "$2"
  if [ "${CLONE_DEFAULT_READ[CLONE_I]}" != 1 ]; then
    [ "$APPLY" != 1 ] || fetch=
    fm_task_copy_resolve_default "$2" "$2" "" "$fetch" || true
    CLONE_DEFAULT_READ[CLONE_I]=1
    CLONE_DEFAULT_REF[CLONE_I]=$FM_TASK_COPY_DEFAULT_REF
    CLONE_DEFAULT_COMMIT[CLONE_I]=$FM_TASK_COPY_DEFAULT_COMMIT
    CLONE_DEFAULT_TREE[CLONE_I]=$FM_TASK_COPY_DEFAULT_TREE
    CLONE_MERGE_DRIVERS[CLONE_I]=$FM_TASK_COPY_MERGE_DRIVERS
    CLONE_DEFAULT_UNASKED[CLONE_I]=$FM_TASK_COPY_UNASKED
  fi
  if [ -z "${CLONE_DEFAULT_REF[CLONE_I]}" ]; then
    FM_TASK_COPY_UNASKED=${CLONE_DEFAULT_UNASKED[CLONE_I]}
    return 1
  fi
  FM_TASK_COPY_DEFAULT_COMMIT=${CLONE_DEFAULT_COMMIT[CLONE_I]}
  FM_TASK_COPY_DEFAULT_TREE=${CLONE_DEFAULT_TREE[CLONE_I]}
  FM_TASK_COPY_MERGE_DRIVERS=${CLONE_MERGE_DRIVERS[CLONE_I]}
  if [ "$REMOVING" = 1 ]; then
    if ! resolved=$(git -C "$2" rev-parse "${CLONE_DEFAULT_REF[CLONE_I]}^{commit}" "${CLONE_DEFAULT_REF[CLONE_I]}^{tree}" 2>/dev/null); then
      FM_TASK_COPY_UNASKED='the content check could not compare with the default branch'
      return 1
    fi
    FM_TASK_COPY_DEFAULT_COMMIT=${resolved%%$'\n'*}
    FM_TASK_COPY_DEFAULT_TREE=${resolved#*$'\n'}
  fi
  fm_task_copy_content_in_resolved "$1" HEAD
}

# Read the whole lock, not just its first line. The launcher pid is what counts;
# owner= is forensic text, as in Vernant's own parser. One terminal newline is
# allowed; extra lines, NUL bytes or any other whitespace are not Vernant's.
sweep_vernant_lock_pid() {  # <lock-file>
  local reason pid
  reason=$(cat "$1" && printf '.') || return 1
  reason=${reason%.}
  reason=${reason%$'\n'}
  # Bash cannot retain NUL bytes. Compare the original file before accepting
  # its parsed text, so binary bytes cannot disappear into a valid lock reason.
  if ! cmp -s "$1" <(printf '%s' "$reason") \
    && ! cmp -s "$1" <(printf '%s\n' "$reason"); then
    return 1
  fi
  pid=$(teardown_vernant_lock_pid "$reason") || return 1
  [[ $reason =~ ^vernant-session-active\ owner=[^[:space:]]+\ launcher=$pid$ ]] || return 1
  printf '%s\n' "$pid"
}

# A durable receipt is written before execute: the driver can remove a lock
# and then fail to remove its copy, or the sweep can stop while it runs. Never
# let a later run reinterpret that partially completed release as an unlocked
# copy that is safe to remove. Report mode only reads these receipts. A receipt
# records the SHA-256 of the creation lock the driver was asked to release, the
# copy's path and the copy's identity (see copy_identity).
retained_receipt() {  # <copy>
  teardown_retained_receipt "$DATA_DIR" "$1"
}

record_driver_retention() {  # <copy> <lock-sha256> <identity> <reason>
  local dest tmp
  dest=$(retained_receipt "$1") || return 1
  mkdir -p "${dest%/*}" || return 1
  tmp=$(mktemp "${dest%/*}/.retained.XXXXXX") || return 1
  if ! printf 'lock-sha256=%s\ncopy=%s\nidentity=%s\n%s\n' "$2" "$1" "$3" "$4" > "$tmp" || ! mv -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# True when a receipt no longer describes what is at its path: it records no lock
# hash, path or copy identity (an older receipt), its path is gone, a different
# copy is there, or the copy there has a different creation lock. The same copy
# with no lock stays protected, because the driver may have released the lock and
# then failed to remove the copy. Sets RECEIPT_STALE_COPY and RECEIPT_STALE_WHY.
# A receipt that is not a regular readable file, or a copy that cannot be read or
# looked up, is not stale.
RECEIPT_STALE_COPY=
RECEIPT_STALE_WHY=

# path_positively_gone (bin/fm-teardown-nested-lib.sh) tells a path that is gone from one
# that exists or cannot be looked up.

receipt_is_stale() {  # <receipt>
  local hash='' copy='' identity='' current actual rc=0
  RECEIPT_STALE_COPY=
  RECEIPT_STALE_WHY=
  { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; } || return 1
  { IFS= read -r hash && IFS= read -r copy && IFS= read -r identity; } < "$1" || true
  case "$copy" in copy=/*) copy=${copy#copy=}; RECEIPT_STALE_COPY=$copy ;; *) copy= ;; esac
  case "$hash" in lock-sha256=*) hash=${hash#lock-sha256=} ;; *) hash= ;; esac
  case "$identity" in identity=*) identity=${identity#identity=} ;; *) identity= ;; esac
  if [ -z "$copy" ] || ! [[ $hash =~ ^[0-9a-f]{64}$ ]] || ! [[ $identity =~ ^[0-9]+:[0-9]+$ ]]; then
    RECEIPT_STALE_WHY="it records no lock hash, copy path and copy identity"
    return 0
  fi
  rc=0; path_positively_gone "$copy" || rc=$?
  case "$rc" in
    0) RECEIPT_STALE_WHY="its copy is gone"; return 0 ;;
    1) ;;
    *) return 1 ;;
  esac
  rc=0
  current=$(copy_identity "$copy") || return 1
  if [ "$current" != "$identity" ]; then
    RECEIPT_STALE_WHY="a different copy is now at its path"
    return 0
  fi
  teardown_copy_lock_file "$copy" || rc=$?
  [ "$rc" = 0 ] || return 1
  actual=$(teardown_ignored_sha256 "$TEARDOWN_FOREIGN_LOCK_FILE") || return 1
  [ "$actual" != "$hash" ] || return 1
  RECEIPT_STALE_WHY="the copy there now has a different creation lock"
}

# A retained record another local home wrote for <copy> (a lane closed its task
# around the kept copy in a shared pool) holds it for this sweep too, so a sweep
# run from this home never asks the driver for another archive. Read-only: another
# home's record is never written, cleared, claimed or closed from here, and a
# stale one is ignored, not removed. A record or a folder that cannot be read
# holds the copy as well, since an unknown is never answered with an archive.
# Sets CLASS and REASON and succeeds when another home holds <copy>.
# Is <dir> a directory this process cannot both read and search? An unknown is a hold.
other_home_dir_blocked() {  # <dir>
  [ -d "$1" ] && { [ ! -r "$1" ] || [ ! -x "$1" ]; }
}

other_home_retained() {  # <copy>
  local state_dir data rec own_data
  own_data=$(fm_task_copy_canonical_dir "$DATA_DIR" 2>/dev/null) || own_data=$DATA_DIR
  for state_dir in ${FM_LOCAL_FIRSTMATE_STATES[@]+"${FM_LOCAL_FIRSTMATE_STATES[@]}"}; do
    data=${state_dir%/*}/data
    # A data directory that exists but cannot be read or searched hides every record in it:
    # an unknown, so the copy is held (an absent one holds nothing).
    if other_home_dir_blocked "$data"; then
      CLASS=HELD-LOCKED
      REASON="the data directory of another local home ($data) cannot be read or searched, so its retained records cannot be read and the driver is not asked"
      return 0
    fi
    [ -d "$data" ] || continue
    [ "$(fm_task_copy_canonical_dir "$data" 2>/dev/null)" != "$own_data" ] || continue
    if other_home_dir_blocked "$data/$CHECK_ID" || other_home_dir_blocked "$data/$CHECK_ID/retained"; then
      CLASS=HELD-LOCKED
      REASON="the retained records of another local home ($data/$CHECK_ID) cannot be read, so the driver is not asked"
      return 0
    fi
    rec=$(teardown_retained_receipt "$data" "$1") || continue
    [ -e "$rec" ] || [ -L "$rec" ] || continue
    if ! { [ -f "$rec" ] && [ ! -L "$rec" ] && [ -r "$rec" ]; }; then
      CLASS=HELD-LOCKED
      REASON="a retained record of another local home ($rec) is not a regular file or cannot be read, so the driver is not asked"
      return 0
    fi
    if ! receipt_is_stale "$rec"; then
      CLASS=HELD-LOCKED
      REASON="driver retained this copy: recorded by another local home in $rec; no retry from this home"
      return 0
    fi
  done
  return 1
}

# A copy whose preserve stayed after a retryable refusal gets a waiting record:
# its path, its identity, the fingerprint of its preservable ignored content as
# the sweep last saw it, and the fingerprint of that latest preserve.
waiting_record() {  # <copy>
  local hash
  hash=$(printf '%s' "$1" | teardown_ignored_sha256) || return 1
  printf '%s/%s/waiting/%s\n' "$DATA_DIR" "$CHECK_ID" "$hash"
}

# Prints one SHA-256 over the path, type and bytes or link target of every file,
# symlink and FIFO that `find <find-args>` lists from <root>, so a copy's
# preservable ignored content and a preserve of it fingerprint alike. Directories
# hold no bytes of their own, and a socket is skipped because preservation never
# copies one. Fails when any of it cannot be read or check's time runs out.
tree_fingerprint() {  # <root> <find-args>...
  local root=$1 rel want out='' sums list rc=0 hasher=(sha256sum) files=()
  shift
  ! command -v shasum >/dev/null 2>&1 || hasher=(shasum -a 256)
  while IFS= read -r -d '' rel; do
    case "$rel" in
      ./*) ;;
      0) continue ;;
      *) return 1 ;;
    esac
    if [ -L "$root/$rel" ]; then
      want=l$(bounded readlink "$root/$rel") || return 1
    elif [ -p "$root/$rel" ]; then
      want=p
    elif [ -f "$root/$rel" ]; then
      files+=("$rel")
      continue
    else
      return 1
    fi
    out="$out$rel"$'\t'"$want"$'\n'
  done < <(cd "$root" && bounded find "$@" ! -type d ! -type s -print0; printf '%s\0' "$?")
  if [ "${#files[@]}" != 0 ]; then
    list=$(mktemp "${TMPDIR:-/tmp}/fm-copy-fingerprint.XXXXXX") || return 1
    if printf '%s\0' "${files[@]}" > "$list"; then
      # shellcheck disable=SC2016 # The child shell expands its own arguments.
      sums=$(bounded bash -c 'exec < "$0" && cd "$1" && shift && exec xargs -0 "$@"' "$list" "$root" "${hasher[@]}") || rc=1
    else
      rc=1
    fi
    rm -f -- "$list"
    [ "$rc" = 0 ] || return 1
    out="$out$sums"$'\n'
  fi
  printf '%s' "$out" | LC_ALL=C sort | teardown_ignored_sha256
}

# The fingerprint of the entries (paths relative to <copy>) given as arguments.
entries_fingerprint() {  # <copy> <entry>...
  local entry copy=$1 paths=()
  shift
  for entry in "$@"; do
    [ -z "$entry" ] || paths+=("./$entry")
  done
  if [ "${#paths[@]}" = 0 ]; then
    printf '' | teardown_ignored_sha256
    return
  fi
  tree_fingerprint "$copy" "${paths[@]}"
}

# The fingerprint of every entry a release of proven <copy> preserves: the locked
# route's by default, the unlocked route's when all mode is requested. The entries come
# as NUL-ended names, so a name that holds a newline is fingerprinted as itself.
content_fingerprint() {  # <copy> [all]
  teardown_ignored_list "$1" "${2:-releasable}" || return 1
  entries_fingerprint "$1" ${TEARDOWN_IGNORED_LIST[@]+"${TEARDOWN_IGNORED_LIST[@]}"}
}

# What shows whether <copy> is idle: those same entries and its regenerable
# directories, which only preservation leaves out.
activity_fingerprint() {  # <copy> [all]
  local dirs dir
  local -a more=()
  teardown_ignored_list "$1" "${2:-releasable}" || return 1
  more=(${TEARDOWN_IGNORED_LIST[@]+"${TEARDOWN_IGNORED_LIST[@]}"})
  dirs=$(teardown_regenerable_ignored "$1") || return 1
  while IFS= read -r dir; do
    [ -z "$dir" ] || more+=("$dir")
  done <<< "$dirs"
  entries_fingerprint "$1" ${more[@]+"${more[@]}"}
}

# The fingerprint of preserve <dir>: its files/ tree, which holds the preserved
# bytes; the library's metadata sits beside it in meta/.
preserve_fingerprint() {  # <dir>
  tree_fingerprint "$1/files" .
}

record_waiting() {  # <copy> <identity> <fingerprint> <preserve-fingerprint>
  local dest tmp
  dest=$(waiting_record "$1") || return 1
  mkdir -p "${dest%/*}" || return 1
  tmp=$(mktemp "${dest%/*}/.waiting.XXXXXX") || return 1
  if ! printf 'copy=%s\nidentity=%s\nfingerprint=%s\npreserved=%s\n' "$1" "$2" "$3" "$4" > "$tmp" || ! mv -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Sets WAIT_FINGERPRINT and WAIT_PRESERVED (empty when unknown) from waiting
# <record> when it names <copy> with <identity>; fails for any other record.
WAIT_FINGERPRINT=
WAIT_PRESERVED=
read_waiting() {  # <record> <copy> <identity>
  local copy='' identity='' fingerprint='' preserved=''
  WAIT_FINGERPRINT=
  WAIT_PRESERVED=
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  { IFS= read -r copy && IFS= read -r identity && IFS= read -r fingerprint && { IFS= read -r preserved || true; }; } < "$1" || return 1
  [ "$copy" = "copy=$2" ] && [ "$identity" = "identity=$3" ] || return 1
  fingerprint=${fingerprint#fingerprint=}
  [[ $fingerprint =~ ^[0-9a-f]{64}$ ]] || return 1
  WAIT_FINGERPRINT=$fingerprint
  preserved=${preserved#preserved=}
  [[ ! $preserved =~ ^[0-9a-f]{64}$ ]] || WAIT_PRESERVED=$preserved
}

# Returns 1 with WAIT_WHY set while the activity fingerprint of <copy>
# differs from the fingerprint its waiting record holds; --apply then records the
# new fingerprint, so the next run can see the content quiet. A copy with no
# record for this same copy is quiet. Quiet content that equals the latest
# preserve sets CONTENT_PRESERVED=1. Returns 2 when the content cannot be read.
WAIT_WHY=
CONTENT_PRESERVED=0
content_quiet() {  # <copy>
  local record identity now preserved
  WAIT_WHY=
  CONTENT_PRESERVED=0
  record=$(waiting_record "$1") || return 2
  [ -e "$record" ] || [ -L "$record" ] || return 0
  identity=$(copy_identity "$1") || return 2
  read_waiting "$record" "$1" "$identity" || return 0
  now=$(activity_fingerprint "$1") || return 2
  if [ "$now" = "$WAIT_FINGERPRINT" ]; then
    preserved=$(content_fingerprint "$1") || return 2
    [ "$preserved" != "$WAIT_PRESERVED" ] || CONTENT_PRESERVED=1
    return 0
  fi
  WAIT_WHY="content changing: its preservable ignored content or regenerable directories changed since the sweep last recorded it, so it is not idle; no preserve and no driver call until a run sees it unchanged"
  if [ "$APPLY" = 1 ] && ! record_waiting "$1" "$identity" "$now" "$WAIT_PRESERVED"; then
    WAIT_WHY="$WAIT_WHY; its new fingerprint could not be recorded"
  fi
  return 1
}

# Sets CLASS and REASON for <copy>, registered by <clone> of <pool> and
# <container>. A clone under a Firstmate home other than this one is judged as
# that home would judge it.
classify() {  # <copy> <clone> <pool> <container>
  local copy=$1 clone=$2 pool=$3 container=$4 top rc admin status count name pid unique pending inner nested
  local home=$FM_HOME state=$STATE locked=0 launcher=
  CLASS=
  REASON=
  if [ "$pool" = - ] && ! [ "$container/state" -ef "$STATE" ]; then
    home=$container
    state=$container/state
  fi
  if [ ! -d "$copy" ]; then
    CLASS=ORPHAN-NO-RECORD
    REASON="its directory is gone; git worktree prune is the repair"
    return 0
  fi
  top=$(git -C "$copy" rev-parse --show-toplevel 2>/dev/null) && top=$(fm_task_copy_canonical_dir "$top")
  if [ "$top" != "$copy" ]; then
    CLASS=ORPHAN-NO-RECORD
    REASON="it is not a readable git worktree root"
    return 0
  fi
  if ! same_repository "$copy" "$clone"; then
    CLASS=ORPHAN-NO-RECORD
    REASON="it does not belong to the repository that registered it"
    return 0
  fi
  if ! git -C "$copy" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
    CLASS=ORPHAN-NO-RECORD
    REASON="its HEAD cannot be resolved"
    return 0
  fi
  pending=$(retained_receipt "$copy") || {
    CLASS=HELD-LOCKED
    REASON="its previous driver disposition cannot be checked"
    return 0
  }
  if { [ -e "$pending" ] || [ -L "$pending" ]; } && ! receipt_is_stale "$pending"; then
    CLASS=HELD-LOCKED
    REASON="driver retained this copy: $(sed -n '4p' "$pending" 2>/dev/null || printf 'receipt unreadable'); no retry until its retained disposition is reconciled"
    return 0
  fi
  if other_home_retained "$copy"; then
    return 0
  fi
  rc=0
  teardown_copy_lock_file "$copy" || rc=$?
  case "$rc" in
    0)
      CLASS=HELD-LOCKED
      REASON="worktree lock: ${TEARDOWN_FOREIGN_LOCK:-no reason given}"
      if ! pid=$(sweep_vernant_lock_pid "$TEARDOWN_FOREIGN_LOCK_FILE"); then
        REASON="$REASON (not the supported Vernant creation-lock format)"
        return 0
      fi
      # The sweep never releases a lock naming a running pid, even when its
      # start is newer than the lock. Teardown's recycled-pid policy is broader.
      rc=0
      fm_task_copy_launcher_state "$pid" || rc=$?
      case "$rc" in
        0)
          REASON="$REASON (launcher $pid is alive; start age=$(teardown_pid_age_secs "$pid" || printf unknown)s; lock mtime=$(file_mtime "$TEARDOWN_FOREIGN_LOCK_FILE" || printf unknown))"
          return 0
          ;;
        1) ;;
        *)
          REASON="$REASON (launcher $pid cannot be observed; absence is not proved)"
          return 0
          ;;
      esac
      REASON="$REASON (launcher $pid is gone; only Vernant's closeout driver releases it)"
      if [ ! -f "$clone/scripts/git-stability/closeout_pr.py" ] \
        || [ ! -x "${FM_TEARDOWN_VERNANT_PYTHON:-$clone/.venv/bin/python}" ]; then
        REASON="$REASON; closeout driver or interpreter unavailable"
        return 0
      fi
      if [ -n "${FM_LOCAL_FIRSTMATE_SKIPPED[*]:-}" ]; then
        REASON="$REASON; a local home's records were not read, so another home's retained record cannot be ruled out and the driver is not asked"
        return 0
      fi
      launcher=$pid
      locked=1
      CLASS=
      REASON=
      ;;
    1) ;;
    *)
      CLASS=ORPHAN-NO-RECORD
      REASON="its lock state cannot be read"
      return 0
      ;;
  esac
  for pending in "$FM_HOME" "$STATE" "$PWD" "$FM_ROOT"; do
    pending=$(fm_task_copy_canonical_dir "$pending") || continue
    case "$pending/" in
      "$copy"/*)
        CLASS=HELD-LIVE-TASK
        REASON="it holds $pending, which this run needs"
        return 0
        ;;
    esac
  done
  rc=0
  FM_HOME=$home fm_task_copy_other_record "" "$state" "$copy" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0)
      CLASS=HELD-LIVE-TASK
      REASON="task $FM_TASK_COPY_OTHER_ID's active record names it as its $FM_TASK_COPY_OTHER_FIELD"
      return 0
      ;;
    1) ;;
    *)
      CLASS=HELD-LIVE-TASK
      REASON="the active task records of $home cannot be read, so none is ruled out"
      return 0
      ;;
  esac
  if [ "$PROC_OK" != 1 ]; then
    CLASS=HELD-LIVE-TASK
    REASON="the process scan failed, so no process is ruled out"
    return 0
  fi
  pid=$(process_inside "$copy")
  if [ -n "$pid" ]; then
    CLASS=HELD-LIVE-TASK
    REASON="process $pid is running inside it"
    return 0
  fi
  if ! status=$(git -C "$copy" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null); then
    CLASS=ORPHAN-NO-RECORD
    REASON="git status cannot read it"
    return 0
  fi
  if [ -n "$status" ]; then
    count=$(printf '%s\n' "$status" | wc -l | tr -d '[:space:]')
    CLASS=HELD-DIRTY
    REASON="$count uncommitted or untracked path(s), first: $(printf '%s\n' "$status" | head -1)"
    return 0
  fi
  admin=$(git -C "$copy" rev-parse --absolute-git-dir 2>/dev/null) || admin=
  for name in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG sequencer; do
    if [ -n "$admin" ] && { [ -e "$admin/$name" ] || [ -L "$admin/$name" ]; }; then
      CLASS=HELD-DIRTY
      REASON="a git operation is in progress in it ($name)"
      return 0
    fi
  done
  # A locked copy's ignored entries are preserved by its driver release, so only
  # an unlocked copy is held for them; an unreadable list holds either kind.
  if ! unique=$(teardown_preservable_ignored "$copy"); then
    CLASS=ORPHAN-NO-RECORD
    REASON="its ignored files cannot be listed, so none is ruled out"
    return 0
  fi
  if [ "$locked" != 1 ] && [ -n "$unique" ]; then
    CLASS=HELD-DIRTY
    REASON="it holds ignored files that exist nowhere else: $(printf '%s' "$unique" | tr '\n' ' ')"
    return 0
  fi
  if ! list_nested "$clone"; then
    CLASS=HELD-DIRTY
    REASON="$(fm_task_copy_unreadable_list_text "its clone's"), so no inner copy is ruled out"
    return 0
  fi
  nested=$FM_TASK_COPY_NESTED
  while IFS= read -r inner; do
    case "$inner" in "$copy"/*) ;; *) continue ;; esac
    [ -d "$inner" ] || continue
    CLASS=HELD-DIRTY
    REASON="another registered copy is inside it: $inner"
    return 0
  done <<< "$nested"
  if ! content_in_default "$copy" "$clone"; then
    CLASS=HELD-UNPUSHED
    REASON="its content is not proved in the default branch${FM_TASK_COPY_UNASKED:+: $FM_TASK_COPY_UNASKED}"
    return 0
  fi
  if [ "$locked" != 1 ]; then
    CLASS=REAPABLE-PROVEN
    REASON="clean, no process, no record, content already in the default branch"
    return 0
  fi
  rc=0
  content_quiet "$copy" || rc=$?
  case "$rc" in
    1)
      CLASS=WAITING
      REASON=$WAIT_WHY
      return 0
      ;;
    2)
      CLASS=ORPHAN-NO-RECORD
      REASON="its preservable ignored content cannot be read"
      return 0
      ;;
  esac
  CLASS=REAPABLE-DRIVER
  REASON="clean, no process, no record, content already in the default branch, Vernant launcher $launcher is gone"
  if [ "$APPLY" != 1 ]; then
    CLASS=PENDING-DRIVER
    REASON="$REASON; driver verdict not checked in report mode, not yet proven removable"
  fi
}

# --- sizes -------------------------------------------------------------------

SCAN_CUT=0
SIZING=1
REGENERABLE_KIB=0
REGENERABLE_COPIES=0
REGENERABLE_UNMEASURED=0
CACHE_NOW=
SIZE_KIB=
CACHE_NEW=

cache_lookup() {  # <copy> <mtime> -> "<measured-at><TAB><KiB>" when fresh
  [ -f "$SIZE_CACHE" ] && [ ! -L "$SIZE_CACHE" ] || return 1
  awk -F '\t' -v p="$1" -v m="$2" -v now="$CACHE_NOW" -v age="$CACHE_MAX_AGE" '
    $1 == p && $2 == m && $4 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && now - $3 < age { print $3 "\t" $4; found = 1; exit }
    END { exit !found }' "$SIZE_CACHE"
}

# Sets SIZE_KIB to the KiB under <path>, or empty when du did not finish or
# printed no size. A cut du marks the scan cut.
du_kib() {  # <path>
  local out rc=0
  SIZE_KIB=
  out=$(run_before_deadline nice -n 20 du -sk -- "$1" 2>/dev/null) || rc=$?
  if fm_timed_out "$rc"; then
    SCAN_CUT=1
    return 0
  fi
  out=${out%%[[:space:]]*}
  case "$out" in ''|*[!0-9]*) return 0 ;; esac
  SIZE_KIB=$out
}

# Sets SIZE_KIB to the size of the directory <dir> in KiB: 0 when it does not
# exist, empty when it was not measured.
measure_dir() {  # <dir>
  SIZE_KIB=0
  [ -d "$1" ] || return 0
  SIZE_KIB=
  [ "$SIZING" = 1 ] || return 0
  du_kib "$1"
}

# Sets SIZE_KIB to the copy's size in KiB, or empty when it was not measured.
# One du at a time; a deadline stops new measurements, never one in flight.
measure_copy() {  # <copy>
  local copy=$1 mtime hit measured=$CACHE_NOW
  SIZE_KIB=
  if [ ! -d "$copy" ]; then
    SIZE_KIB=0
    return 0
  fi
  mtime=$(file_mtime "$copy") || mtime=
  case "$mtime" in ''|*[!0-9]*) return 0 ;; esac
  if hit=$(cache_lookup "$copy" "$mtime"); then
    # The entry keeps its original measurement time, so cache-max-age bounds
    # how long an unchanged root mtime can hide growth deeper in the copy.
    SIZE_KIB=${hit#*$'\t'}
    CACHE_NEW="$CACHE_NEW$copy"$'\t'"$mtime"$'\t'"${hit%%$'\t'*}"$'\t'"$SIZE_KIB"$'\n'
    return 0
  fi
  [ "$SIZING" = 1 ] || return 0
  # The watcher kills a check that outlives its bound and keeps nothing, so a
  # measurement that cannot finish inside the time left is cut, not awaited.
  du_kib "$copy"
  [ -n "$SIZE_KIB" ] || return 0
  CACHE_NEW="$CACHE_NEW$copy"$'\t'"$mtime"$'\t'"$measured"$'\t'"$SIZE_KIB"$'\n'
}

# --- the scan ----------------------------------------------------------------

# Report mode adds the regenerable bytes of a proven copy to its reason and to the
# run's total. Those bytes go with the copy and are never preserved. A held copy
# keeps its reason. Call it before measure_copy, which SIZE_KIB belongs to.
note_regenerable() {  # <copy>
  local dirs dir total=0 unmeasured=0
  case "$CLASS" in REAPABLE-PROVEN|PENDING-DRIVER) ;; *) return 0 ;; esac
  dirs=$(teardown_regenerable_ignored "$1") || {
    REGENERABLE_UNMEASURED=$((REGENERABLE_UNMEASURED + 1))
    REASON="$REASON; regenerable ? GiB, its directories cannot be listed"
    return 0
  }
  [ -n "$dirs" ] || return 0
  while IFS= read -r dir; do
    SIZE_KIB=
    [ "$SIZING" != 1 ] || du_kib "$1/$dir"
    if [ -n "$SIZE_KIB" ]; then total=$((total + SIZE_KIB)); else unmeasured=1; fi
  done <<< "$dirs"
  if [ "$unmeasured" = 1 ]; then
    REGENERABLE_UNMEASURED=$((REGENERABLE_UNMEASURED + 1))
    REASON="$REASON; regenerable ? GiB removed with it, not preserved"
    return 0
  fi
  REGENERABLE_KIB=$((REGENERABLE_KIB + total))
  REGENERABLE_COPIES=$((REGENERABLE_COPIES + 1))
  REASON="$REASON; regenerable $(kib_to_gib "$total") GiB removed with it, not preserved"
}

# One line per copy: container, pool, clone, copy, class, KiB net of the copies
# nested in it ("-" when unmeasured), reason. Empty fields are never used; tab is
# IFS whitespace, so read would merge them.
COPIES=

# Subtracts each copy's directly nested copies from it, so no byte counts twice.
net_sizes() {
  awk 'BEGIN { FS = OFS = "\t" }
    { row[NR] = $0; copy[NR] = $4; size[NR] = $6; n = NR }
    END {
      for (i = 1; i <= n; i++) {
        net = size[i]
        if (net != "-") {
          for (j = 1; j <= n; j++) {
            if (j == i || index(copy[j], copy[i] "/") != 1) continue
            near = 1
            for (k = 1; k <= n; k++) {
              if (k == i || k == j) continue
              if (index(copy[k], copy[i] "/") == 1 && index(copy[j], copy[k] "/") == 1) { near = 0; break }
            }
            if (near && size[j] != "-") net -= size[j]
          }
          if (net < 0) net = 0
        }
        split(row[i], f, "\t")
        print f[1], f[2], f[3], f[4], f[5], net, f[7]
      }
    }'
}

# One "age-in-seconds<TAB>copy<TAB>task<TAB>age<TAB>source" line per live copy,
# the first field -1 when the age is unknown.
LIVE_NESTED_ROWS=
LIVE_NESTED_COUNT=0
LIVE_NESTED_FACT_NEW=0
LIVE_RECORD_NEW=

# A named fact, independent of the removal classifier (locks take precedence
# there). The enclosing clone is already proved by list_nested; only custody
# comes from records, never from a process-table guess or a directory walker.
# The age is the lock's when the copy is locked and the directory's when it is
# not; a lock state the probe could not read leaves source and age unknown
# rather than naming the directory of a copy that may be locked.
record_live_nested_copy() {  # <copy> <clone>
  local copy=$1 clone=$2 owner stamp='' secs=-1 age=unknown source=unknown rc=0
  [ -d "$copy" ] || return 0
  owner=$(printf '%s' "$LIVE_TASK_COPIES" | awk -F '\t' -v c="$copy" -v root="$clone" '
    ($1 == root || index($1, root "/") == 1) && index(c, $1 "/") == 1 { print $2; exit }')
  [ -n "$owner" ] || return 0
  teardown_copy_lock_file "$copy" || rc=$?
  case "$rc" in
    0) stamp=$(file_mtime "$TEARDOWN_FOREIGN_LOCK_FILE") || stamp=; source=lock ;;
    1) stamp=$(file_mtime "$copy") || stamp=; source=directory ;;
  esac
  case "$stamp" in
    ''|*[!0-9]*) ;;
    *) secs=$((CACHE_NOW - stamp)); [ "$secs" -ge 0 ] || secs=0; age=${secs}s ;;
  esac
  LIVE_NESTED_COUNT=$((LIVE_NESTED_COUNT + 1))
  LIVE_NESTED_ROWS="$LIVE_NESTED_ROWS$secs"$'\t'"$copy"$'\t'"${owner%.meta}"$'\t'"$age"$'\t'"$source"$'\n'
}

scan_clone() {  # <pool> <container> <clone>
  local pool=$1 container=$2 clone=$3 copy nested
  if ! list_nested "$clone"; then
    add_note "clone $clone was not read: $(fm_task_copy_unreadable_list_text its)"
    return 0
  fi
  nested=$FM_TASK_COPY_NESTED
  # A dedicated descriptor keeps every command inside the loop off its input.
  while IFS= read -r copy <&4; do
    [ -n "$copy" ] || continue
    CLASSIFY_BOUNDED=1
    record_live_nested_copy "$copy" "$clone"
    CLASSIFY_BOUNDED=0
    if [ "$SCAN_MODE" = check ]; then
      CLASS=UNCLASSIFIED
      REASON="check does not classify; run bin/fm-copy-sweep.sh for the class"
    else
      classify "$copy" "$clone" "$pool" "$container"
    fi
    [ "$SCAN_MODE" != report ] || note_regenerable "$copy"
    measure_copy "$copy"
    ROWS="$ROWS$container"$'\t'"$pool"$'\t'"$clone"$'\t'"$copy"$'\t'"$CLASS"$'\t'"${SIZE_KIB:--}"$'\t'"$(printf '%s' "$REASON" | tr '\t\n' '  ')"$'\n'
  done 4< <(printf '%s\n' "$nested" | LC_ALL=C sort -u)
}

scan() {  # <mode>
  CACHE_NEW=
  CACHE_NOW=$(now_epoch)
  SCAN_CUT=0
  SCAN_MODE=$1
  ROWS=
  LIVE_NESTED_ROWS=
  LIVE_NESTED_COUNT=0
  LIVE_NESTED_FACT_NEW=0
  # check measures every copy but classifies only the ones it names in a wake,
  # so its time goes to the sizes the budget needs.
  [ "$1" = check ] || scan_processes
  enumerate_clones
  COPIES=$(printf '%s' "$ROWS" | net_sizes)
}

# --- removal -----------------------------------------------------------------

REMOVAL_REPORT=
REMOVED_COUNT=0
FAILED_COUNT=0
FREED_KIB=0
FREED_UNMEASURED=0

log_removal() {  # <copy> <clone> <head> <branch> <kib> <preserved-kib> <proof>
  mkdir -p "$DATA_DIR" 2>/dev/null || return 1
  printf '%s\tremoved\t%s\tclone=%s\thead=%s\tbranch=%s\tkib=%s\tpreserved_kib=%s\tproof=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" "$4" "$5" "$6" "$7" >> "$REMOVAL_LOG"
}

# <KiB> as GiB, or "-" when it was not measured.
gib_or_dash() {  # <KiB or ->
  case "$1" in ''|*[!0-9]*) printf -- '-' ;; *) kib_to_gib "$1" ;; esac
}

# The driver's own reason as "<reason>: " when its whole answer is one JSON
# document with a non-empty string "reason", otherwise nothing. The driver prints
# its keys sorted, so a long answer can cut off before its reason; this puts the
# reason first. It is display text only and never grants or refuses anything.
driver_reason_prefix() {  # <driver output>
  local reason
  reason=$(printf '%s' "$1" | jq -s -r 'if length == 1 and (.[0] | type == "object" and (.reason | type == "string") and .reason != "") then .[0].reason else empty end' 2>/dev/null) || return 0
  [ -z "$reason" ] || printf '%s: ' "$(fm_refuse_text "${reason:0:600}")"
}

# The plan's process group, while one runs. Killing the whole group is the only
# way the driver and what it started stop with the sweep, so every exit path of
# the plan, and the sweep's own signal traps, go through stop_plan.
PLAN_PID=
stop_plan() {
  [ -z "$PLAN_PID" ] || kill -s KILL -- "-$PLAN_PID" 2>/dev/null
  PLAN_PID=
}

# Asks Vernant's closeout driver, in plan mode, whether it would release <copy>,
# before ignored payload is copied or hashed. The copy stays unless the driver exits 0
# AND states allowed=true; a non-zero exit, silence, an unparsable verdict, or
# no answer within the plan timeout (FM_COPY_SWEEP_PLAN_TIMEOUT seconds, 120 by
# default) all keep it, with PLAN_WHY holding the driver's own words. The plan
# runs as the leader of its own process group, and the timeout kills that whole
# group, so the driver and anything it started never outlive the sweep.
PLAN_WHY=
driver_plan_allows() {  # <clone> <copy>
  local dir rc=0 limit ticks=0 timed_out=0 pid
  limit=${FM_COPY_SWEEP_PLAN_TIMEOUT:-120}
  case "$limit" in ''|*[!0-9]*) limit=0 ;; esac
  limit=$((10#$limit))
  [ "$limit" -ge 1 ] || limit=120
  dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-sweep-plan.XXXXXX") || {
    PLAN_WHY="its closeout driver could not be planned (no temporary directory)"
    return 1
  }
  set -m
  (
    local r=0
    teardown_run_closeout "$1" "$2" plan "$dir/verdict" || r=$?
    printf '%s' "$TEARDOWN_CLOSEOUT_OUT" > "$dir/out"
    printf '%s' "$r" > "$dir/rc"
  ) </dev/null &
  pid=$!
  PLAN_PID=$pid
  set +m
  while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt $((limit * 10)) ]; do
    sleep 0.1
    ticks=$((ticks + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    timed_out=1
  fi
  stop_plan
  wait "$pid" 2>/dev/null
  rc=$(cat "$dir/rc" 2>/dev/null) || rc=1
  TEARDOWN_CLOSEOUT_OUT=$(cat "$dir/out" 2>/dev/null) || TEARDOWN_CLOSEOUT_OUT=
  TEARDOWN_CLOSEOUT_STDOUT=$(cat "$dir/verdict" 2>/dev/null) || TEARDOWN_CLOSEOUT_STDOUT=
  rm -f "$dir/out" "$dir/rc" "$dir/verdict"
  rmdir "$dir" 2>/dev/null
  if [ "$timed_out" = 1 ]; then
    PLAN_WHY="its closeout driver did not answer within ${limit}s"
    return 1
  fi
  PLAN_WHY=$(printf '%s' "$TEARDOWN_CLOSEOUT_OUT" | tr '\n\t' '  ')
  PLAN_WHY="$(driver_reason_prefix "$TEARDOWN_CLOSEOUT_STDOUT")${PLAN_WHY:0:600}"
  if [ "$rc" != 0 ] || ! teardown_closeout_plan_verdict_allows "$TEARDOWN_CLOSEOUT_STDOUT"; then
    PLAN_WHY="its closeout driver would not release it (exit ${rc:-1}): ${PLAN_WHY:-no output}"
    return 1
  fi
  if teardown_closeout_plan_verdict_retains_tree "$TEARDOWN_CLOSEOUT_STDOUT"; then
    PLAN_WHY="its closeout driver keeps a tree with unique ignored files after archiving them (ignored_payload_disposition=archive_then_retain_tree) and never removes it automatically: $PLAN_WHY"
    return 1
  fi
}

# A driver plan and preservation can take time. Re-read every ownership,
# liveness and content proof, and bind execution to exactly the HEAD and lock
# bytes the plan saw. A changed valid Vernant lock is still a changed owner.
release_still_proven() {  # <clone> <copy> <pool> <container> <HEAD> <lock-sha256>
  local actual_head actual_lock
  scan_processes
  classify "$2" "$1" "$3" "$4"
  if [ "$CLASS" != REAPABLE-DRIVER ]; then
    echo "REFUSED: $2 is no longer proven after its plan: $CLASS, $REASON" >&2
    return 1
  fi
  actual_head=$(git -C "$2" rev-parse HEAD 2>/dev/null) || return 1
  actual_lock=$(teardown_ignored_sha256 "$TEARDOWN_FOREIGN_LOCK_FILE") || return 1
  if [ "$actual_head" != "$5" ] || [ "$actual_lock" != "$6" ]; then
    echo "REFUSED: $2 changed HEAD or creation-lock bytes after its plan; it was not released." >&2
    return 1
  fi
}

# True when the driver's execute refusal is one the driver itself names
# temporary: exit 3, and its whole answer is one JSON document refusing with
# reason cleanup_lease_conflict or cleanup_skipped_live_or_unknown.
execute_refusal_is_temporary() {  # <exit>
  [ "$1" = 3 ] || return 1
  printf '%s' "$TEARDOWN_CLOSEOUT_STDOUT" | jq -s -e 'length == 1 and (.[0] | type == "object" and .allowed == false and (.reason == "cleanup_lease_conflict" or .reason == "cleanup_skipped_live_or_unknown"))' >/dev/null 2>&1
}

# True when <copy> is still the same copy and still holds exactly <lock-sha256>,
# so nothing was released and its ignored originals are still in it. A changed
# or absent lock is a partial release.
copy_still_holds() {  # <copy> <identity> <lock-sha256>
  local actual rc=0
  actual=$(copy_identity "$1") || return 1
  [ "$actual" = "$2" ] || return 1
  teardown_copy_lock_file "$1" || rc=$?
  [ "$rc" = 0 ] || return 1
  actual=$(teardown_ignored_sha256 "$TEARDOWN_FOREIGN_LOCK_FILE") || return 1
  [ "$actual" = "$3" ]
}

# True when every directory, file, symlink and FIFO in preserve <dir>'s files/
# tree is still at the same path in <copy>, with the same bytes or link target; a
# socket holds no bytes and is skipped. An original that is missing, different
# or cannot be compared, or a preserve with no files/ tree, returns 1.
preserve_still_in_copy() {  # <dir> <copy>
  local rel status='' want have tree=$1/files
  set -- "$tree" "$2"
  while IFS= read -r -d '' rel; do
    case "$rel" in
      ./*|.) ;;
      *) status=$rel; continue ;;
    esac
    if [ -L "$1/$rel" ]; then
      [ -L "$2/$rel" ] || return 1
      want=$(readlink "$1/$rel") && have=$(readlink "$2/$rel") || return 1
      [ "$want" = "$have" ] || return 1
    elif [ -d "$1/$rel" ]; then
      [ -d "$2/$rel" ] && [ ! -L "$2/$rel" ] || return 1
    elif [ -f "$1/$rel" ]; then
      [ -f "$2/$rel" ] && [ ! -L "$2/$rel" ] && cmp -s "$1/$rel" "$2/$rel" || return 1
    elif [ -p "$1/$rel" ]; then
      [ -p "$2/$rel" ] && [ ! -L "$2/$rel" ] || return 1
    elif [ ! -S "$1/$rel" ]; then
      return 1
    fi
  done < <(cd "$1" && find . -print0; printf '%s\0' "$?")
  [ "$status" = 0 ]
}

# The preserve directory this run built for <copy> under <release-id>.
run_preserve_dir() {  # <copy> <release-id>
  local key
  key=$(printf '%s' "$1" | teardown_ignored_sha256) || return 1
  printf '%s/%s/nested-copy-preserved/%s\n' "$DATA_DIR" "$2" "$key"
}

# Removes preserve <dir> of <copy> under <release-id>, and its parents once empty,
# only while preserve_still_in_copy proves every preserved original is still in the
# copy unchanged. On refusal DISCARD_WHY says which check refused.
DISCARD_WHY=
discard_preserve_dir() {  # <dir> <copy> <release-id>
  DISCARD_WHY="it is not a plain directory"
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  DISCARD_WHY="not every preserved original is still unchanged in the copy"
  preserve_still_in_copy "$1" "$2" || return 1
  DISCARD_WHY="it could not be removed"
  rm -rf -- "$1" || return 1
  rmdir "${1%/*}" "$DATA_DIR/$3" 2>/dev/null || true
}

# Removes the preserve directory this run built for locked <copy> under
# <release-id>, only while copy_still_holds proves nothing was released and
# discard_preserve_dir's proof holds; a run that built none has nothing to discard.
# A preserve from any other run is never touched.
discard_run_preserve() {  # <copy> <identity> <lock-sha256> <release-id>
  local dir
  DISCARD_WHY="its path could not be hashed"
  dir=$(run_preserve_dir "$1" "$4") || return 1
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  DISCARD_WHY="the copy's identity or creation-lock bytes changed"
  copy_still_holds "$1" "$2" "$3" || return 1
  discard_preserve_dir "$dir" "$1" "$4"
}

# The unlocked route's form: this run's preserve of a copy it did not remove goes
# only while the same copy still holds every preserved original unchanged.
discard_unlocked_preserve() {  # <copy> <identity> <release-id>
  local dir actual
  dir=$(run_preserve_dir "$1" "$3") || return 0
  [ -e "$dir" ] || [ -L "$dir" ] || return 0
  actual=$(copy_identity "$1") && [ "$actual" = "$2" ] || return 0
  discard_preserve_dir "$dir" "$1" "$3" || true
}

# After a retryable refusal, discards this run's preserve as discard_run_preserve
# allows. A preserve that has to stay is now the latest preserve: the copy's
# current fingerprint and that preserve's are recorded, so later runs hold the
# copy WAITING while its content keeps changing and preserve again only content
# that differs from it. Sets RETRY_PRESERVE to what happened, and returns 0 only
# when no preserve from this run is kept.
RETRY_PRESERVE=
retry_after_preserve() {  # <copy> <identity> <lock-sha256> <release-id>
  local now dir preserved=''
  RETRY_PRESERVE="no preserve from this run is kept"
  discard_run_preserve "$1" "$2" "$3" "$4" && return 0
  RETRY_PRESERVE="this run's preserve stays, because $DISCARD_WHY; later runs wait while the copy's content keeps changing and preserve again only content that differs from it"
  if dir=$(run_preserve_dir "$1" "$4") && [ -d "$dir" ] && [ ! -L "$dir" ]; then
    preserved=$(preserve_fingerprint "$dir") || preserved=
  fi
  if ! now=$(activity_fingerprint "$1") || ! record_waiting "$1" "$2" "$now" "$preserved"; then
    RETRY_PRESERVE="$RETRY_PRESERVE, but its content fingerprint could not be recorded"
  fi
  return 1
}

# Preserves the ignored entries of a REAPABLE-DRIVER copy, unless the classify of
# its first proof found its quiet content equal to its latest preserve
# (CONTENT_PRESERVED), then releases and removes it through Vernant's own closeout
# driver, which is the only supported release for its creation lock. The
# preservation lands under this sweep's data directory in <release-id>, keyed by
# run stamp and HEAD; the preservation helper keys each copy by its path. Retained outcomes are never preserved again.
# The library owns preservation and the driver run; the sweep prints its own
# REFUSED line on stderr, because the library's envelope names a teardown command
# built from the release id, which is no task id. Returns 2 when it stopped
# before the driver's execute ran.
teardown_driver_release() {  # <clone> <copy> <release-id> <pool> <container> <HEAD> <lock-sha256>
  local clone=$1 copy=$2 rc=0 saved_data=${DATA-} saved_id=${ID-} shown words identity preserved want now dir activity
  shown=$(fm_refuse_text "$copy")
  release_still_proven "$clone" "$copy" "$4" "$5" "$6" "$7" || return 2
  preserved=$CONTENT_PRESERVED
  want=$WAIT_PRESERVED
  if ! identity=$(copy_identity "$copy"); then
    echo "REFUSED: cannot record the driver release of $shown; it was not executed." >&2
    return 2
  fi
  if ! activity=$(activity_fingerprint "$copy"); then
    rc=1
  elif [ "$preserved" != 1 ]; then
    DATA=$DATA_DIR
    ID=$3
    teardown_preserve_ignored "$copy" releasable || rc=$?
    DATA=$saved_data
    ID=$saved_id
  fi
  if [ "$rc" != 0 ]; then
    echo "REFUSED: the ignored files of $shown could not be preserved in $DATA_DIR/$3/nested-copy-preserved; it was not removed. human-only-exit: Which owner-approved storage or disposition preserves them? The next sweep run tries again; no removal or forced cleanup is authorized." >&2
    return 2
  fi
  if ! release_still_proven "$clone" "$copy" "$4" "$5" "$6" "$7"; then
    retry_after_preserve "$copy" "$identity" "$7" "$3"
    echo "$RETRY_PRESERVE; the next sweep run plans it again." >&2
    return 2
  fi
  if [ "$preserved" != 1 ]; then
    want=
    if dir=$(run_preserve_dir "$copy" "$3"); then
      if [ -e "$dir" ] || [ -L "$dir" ]; then
        want=$(preserve_fingerprint "$dir") || want=
      else
        want=$(printf '' | teardown_ignored_sha256) || want=
      fi
    fi
  fi
  if [ -z "$want" ] || ! now=$(content_fingerprint "$copy") || [ "$now" != "$want" ] \
    || ! now=$(activity_fingerprint "$copy") || [ "$now" != "$activity" ]; then
    if retry_after_preserve "$copy" "$identity" "$7" "$3" && now=$(activity_fingerprint "$copy"); then
      read_waiting "$(waiting_record "$copy")" "$copy" "$identity" || true
      record_waiting "$copy" "$identity" "$now" "$WAIT_PRESERVED" \
        || RETRY_PRESERVE="$RETRY_PRESERVE, but its content fingerprint could not be recorded"
    fi
    echo "REFUSED: the preservable ignored content of $shown changed after it was preserved, or could not be compared with its preserve; it was not released. $RETRY_PRESERVE; the next sweep run plans it again." >&2
    return 2
  fi
  if ! copy_still_holds "$copy" "$identity" "$7" \
    || ! record_driver_retention "$copy" "$7" "$identity" "driver release incomplete; the copy remains protected even if its lock was released"; then
    retry_after_preserve "$copy" "$identity" "$7" "$3"
    echo "REFUSED: cannot record the driver release of $shown; it was not executed. $RETRY_PRESERVE; the next sweep run plans it again." >&2
    return 2
  fi
  rc=0
  teardown_run_closeout "$clone" "$copy" || rc=$?
  if [ "$rc" != 0 ]; then
    words="$(driver_reason_prefix "$TEARDOWN_CLOSEOUT_STDOUT")$(fm_refuse_text "${TEARDOWN_CLOSEOUT_OUT:0:600}")"
    if execute_refusal_is_temporary "$rc" && copy_still_holds "$copy" "$identity" "$7"; then
      retry_after_preserve "$copy" "$identity" "$7" "$3"
      if rm -f -- "$(retained_receipt "$copy")"; then
        echo "REFUSED: Vernant's closeout driver did not release $shown (exit $rc): $words; the driver names this refusal temporary and released nothing, so $RETRY_PRESERVE; the next sweep run plans it again." >&2
        return 1
      fi
    fi
    record_driver_retention "$copy" "$7" "$identity" "exit $rc: $words" || true
    echo "REFUSED: Vernant's closeout driver did not release $shown (exit $rc): $words" >&2
    if [ "$rc" = 3 ] && [[ $TEARDOWN_CLOSEOUT_STDOUT == *cleanup_ignored_payload_archived_tree_retained* ]]; then
      return 3
    fi
    return 1
  fi
}

# Removes each stale driver-retention receipt and lists it. Only a receipt that
# receipt_is_stale proves no longer describes its path is removed. Also removes,
# without listing, each waiting record whose copy is gone or is a different copy.
clear_stale_receipts() {
  local receipt copy identity rc
  for receipt in "$DATA_DIR/$CHECK_ID/retained"/*; do
    [ -e "$receipt" ] || [ -L "$receipt" ] || continue
    receipt_is_stale "$receipt" || continue
    if rm -f -- "$receipt"; then
      REMOVAL_REPORT="${REMOVAL_REPORT}RECEIPT-CLEARED"$'\t'"${RECEIPT_STALE_COPY:-$receipt}"$'\t'"stale driver-retention receipt removed: $RECEIPT_STALE_WHY"$'\n'
    else
      FAILED_COUNT=$((FAILED_COUNT + 1))
      REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"${RECEIPT_STALE_COPY:-$receipt}"$'\t'"its stale driver-retention receipt could not be removed"$'\n'
    fi
  done
  for receipt in "$DATA_DIR/$CHECK_ID/waiting"/*; do
    [ -e "$receipt" ] || [ -L "$receipt" ] || continue
    copy=$(sed -n '1s/^copy=//p' "$receipt" 2>/dev/null) || continue
    if [ -n "$copy" ]; then
      rc=0; path_positively_gone "$copy" || rc=$?
      case "$rc" in
        0) ;;
        1)
          identity=$(copy_identity "$copy") || continue
          ! read_waiting "$receipt" "$copy" "$identity" || continue
          ;;
        *) continue ;;
      esac
    fi
    rm -f -- "$receipt" 2>/dev/null || true
  done
}

# Removes the REAPABLE-PROVEN and REAPABLE-DRIVER copies, one at a time, deepest
# path first, each proved again just before its own removal. An unlocked copy
# goes by plain `git worktree remove` run from the registering clone: it refuses
# a dirty or locked copy by itself. A driver-releasable copy goes through
# Vernant's closeout driver, planned first: a copy the plan refuses is held with
# the driver's reason and nothing is copied. A failure after the plan was allowed
# leaves the copy and is reported, never retried harder.
apply_removals() {
  local line container pool clone copy kib head branch err refusal freed gone='' held='' stamp
  local release_id preserve_dir preserved net release_rc receipt lock_hash earlier identity
  local driver_slots=0 driver_limit deferred='' registered enumeration_rc want now activity moved why head_read after after_read unread
  driver_limit=${FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT:-5}
  case "$driver_limit" in ''|*[!0-9]*) driver_limit=0 ;; esac
  driver_limit=$((10#$driver_limit))
  [ "$driver_limit" -ge 1 ] || driver_limit=5
  stamp=$(date -u +%Y%m%dT%H%M%SZ).$$
  read -r SCANNED_COUNT SCANNED_KIB SCANNED_UNMEASURED <<< "$(printf '%s\n' "$COPIES" | awk -F '\t' 'NF { n++; if ($6 == "-") u++; else k += $6 } END { printf "%d %.0f %d\n", n, k, u }')"
  REMOVAL_REPORT=
  REMOVED_COUNT=0
  FAILED_COUNT=0
  FREED_KIB=0
  FREED_UNMEASURED=0
  REMOVING=1
  clear_stale_receipts
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r container pool clone copy _ kib _ <<< "$line"
    scan_processes
    classify "$copy" "$clone" "$pool" "$container"
    case "$CLASS" in
      REAPABLE-PROVEN) ;;
      REAPABLE-DRIVER) ;;
      *)
        REMOVAL_REPORT="${REMOVAL_REPORT}SKIPPED"$'\t'"$copy"$'\t'"no longer proven: $CLASS, $REASON"$'\n'
        continue
        ;;
    esac
    head_read=1
    head=$(git -C "$copy" rev-parse HEAD 2>/dev/null) || { head=unknown; head_read=0; }
    branch=$(git -C "$copy" symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=detached
    preserve_dir=
    earlier=0
    if [ "$CLASS" = REAPABLE-DRIVER ]; then
      if [ "$driver_slots" -ge "$driver_limit" ]; then
        deferred="$deferred$copy"$'\n'
        continue
      fi
      earlier=$CONTENT_PRESERVED
      # The copy is Vernant-locked with a launcher pid that is not running. Its
      # driver is the only supported release: it unlocks and removes, after the
      # teardown library preserved every ignored entry it holds.
      lock_hash=$(teardown_ignored_sha256 "$TEARDOWN_FOREIGN_LOCK_FILE") || {
        held="$held$copy"$'\t'"its creation-lock bytes could not be hashed"$'\n'
        continue
      }
      if ! driver_plan_allows "$clone" "$copy"; then
        held="$held$copy"$'\t'"$PLAN_WHY"$'\n'
        continue
      fi
      release_id="$CHECK_ID/$stamp-$head"
      preserve_dir=$(run_preserve_dir "$copy" "$release_id") || {
        held="$held$copy"$'\t'"its preservation identity could not be hashed"$'\n'
        continue
      }
      release_rc=0
      identity=$(copy_identity "$copy") || identity=
      err=$(teardown_driver_release "$clone" "$copy" "$release_id" "$pool" "$container" "$head" "$lock_hash" 2>&1) || release_rc=$?
      if [ "$release_rc" != 2 ]; then
        enumeration_rc=0
        list_nested "$clone" || enumeration_rc=$?
        registered=$FM_TASK_COPY_NESTED
        if ! { copy_still_holds "$copy" "$identity" "$lock_hash" \
          && [ "$enumeration_rc" = 0 ] && grep -qxF "$copy" <<< "$registered"; }; then
          driver_slots=$((driver_slots + 1))
        fi
      fi
      if [ "$release_rc" = 3 ]; then
        held="$held$copy"$'\t'"$(printf '%s' "$err" | tr '\n\t' '  ')"$'\n'
        REMOVAL_REPORT="${REMOVAL_REPORT}KEPT"$'\t'"$copy"$'\t'"$(printf '%s' "$err" | tr '\n\t' '  ')"$'\n'
        continue
      fi
      if [ "$release_rc" != 0 ]; then
        FAILED_COUNT=$((FAILED_COUNT + 1))
        refusal=$(printf '%s\n' "$err" | sed -n '/^REFUSED:/,$p')
        REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"the copy was left: $(printf '%s' "${refusal:-$err}" | tr '\n\t' '  ')"$'\n'
        continue
      fi
    else
      # Classification still holds unique non-cache ignored work. Preserve the
      # other disposable classes too, then prove their actual bytes match; neither
      # a class name nor a manifest alone is custody evidence. Regenerable
      # directories go with the copy.
      release_id="$CHECK_ID/$stamp-$head"
      preserve_dir=$(run_preserve_dir "$copy" "$release_id") || preserve_dir=
      identity=$(copy_identity "$copy") || identity=
      if [ -z "$preserve_dir" ] || ! activity=$(activity_fingerprint "$copy" all) \
        || ! err=$(DATA="$DATA_DIR" ID="$release_id" teardown_preserve_ignored "$copy" all 2>&1); then
        FAILED_COUNT=$((FAILED_COUNT + 1))
        REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"ignored payload could not be preserved; the copy was left"$'\n'
        continue
      fi
      # Preservation takes time: recheck custody, commits and uncommitted work
      # before the last source/preserve comparison and non-force removal.
      scan_processes
      classify "$copy" "$clone" "$pool" "$container"
      # A report names a cause only from a read that worked: "changed after
      # preservation" needs both HEAD reads to have succeeded and differ; a read
      # that failed is named instead, with no claim about the copy.
      unread=
      after=
      after_read=1
      after=$(git -C "$copy" rev-parse HEAD 2>/dev/null) || after_read=0
      [ "$head_read" = 1 ] || unread="the copy's HEAD could not be read before preservation"
      [ "$after_read" = 1 ] || unread="${unread:+$unread, and }the copy's HEAD could not be read after preservation"
      moved=0
      [ -n "$unread" ] || [ "$after" = "$head" ] || moved=1
      if [ "$CLASS" != REAPABLE-PROVEN ] || [ "$moved" = 1 ] || [ -n "$unread" ]; then
        discard_unlocked_preserve "$copy" "$identity" "$release_id"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        # The report also gives classify's own class and reason when the
        # reclassification is not REAPABLE-PROVEN.
        why=
        [ "$moved" = 0 ] || why="copy changed after preservation"
        [ -z "$unread" ] || why="${why:+$why; }$unread"
        [ "$CLASS" = REAPABLE-PROVEN ] || why="${why:+$why; }it is now $CLASS: $REASON"
        REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"$(printf '%s' "$why" | tr '\n\t' '  '); the copy was left"$'\n'
        continue
      fi
      want=
      if [ -d "$preserve_dir" ] && [ ! -L "$preserve_dir" ]; then
        want=$(preserve_fingerprint "$preserve_dir") || want=
      elif [ ! -e "$preserve_dir" ] && [ ! -L "$preserve_dir" ]; then
        want=$(printf '' | teardown_ignored_sha256) || want=
        preserve_dir=
      fi
      if [ -z "$want" ] || ! now=$(content_fingerprint "$copy" all) || [ "$now" != "$want" ] \
        || ! now=$(activity_fingerprint "$copy" all) || [ "$now" != "$activity" ]; then
        discard_unlocked_preserve "$copy" "$identity" "$release_id"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"ignored payload changed, or its preservation is missing, unreadable or differs by hash; the copy was left"$'\n'
        continue
      fi
      if ! err=$(git -C "$clone" worktree remove -- "$copy" 2>&1); then
        discard_unlocked_preserve "$copy" "$identity" "$release_id"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"git worktree remove refused and the copy was left: $(printf '%s' "$err" | head -1)"$'\n'
        continue
      fi
    fi
    if ! list_nested "$clone"; then
      FAILED_COUNT=$((FAILED_COUNT + 1))
      REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"its registration after removal could not be proved: $(fm_task_copy_unreadable_list_text "its clone's"); no retention receipt was cleared"$'\n'
      continue
    fi
    registered=$FM_TASK_COPY_NESTED
    if [ -e "$copy" ] || [ -L "$copy" ] || grep -qxF "$copy" <<< "$registered"; then
      FAILED_COUNT=$((FAILED_COUNT + 1))
      REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"it is still present or registered after its removal"$'\n'
      continue
    fi
    receipt=$(retained_receipt "$copy") || receipt=
    if [ -n "$receipt" ] && ! rm -f -- "$receipt"; then
      FAILED_COUNT=$((FAILED_COUNT + 1))
      REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"removed but its retention receipt could not be cleared"$'\n'
    fi
    receipt=$(waiting_record "$copy") && rm -f -- "$receipt" 2>/dev/null
    REMOVED_COUNT=$((REMOVED_COUNT + 1))
    gone="$gone$copy"$'\n'
    preserved=0
    if [ "$earlier" = 1 ]; then
      preserved=-
    elif [ -n "$preserve_dir" ]; then
      measure_dir "$preserve_dir"
      preserved=${SIZE_KIB:--}
    fi
    if [[ $kib =~ ^[0-9]+$ && $preserved =~ ^[0-9]+$ ]]; then
      net=$((kib - preserved))
      [ "$net" -ge 0 ] || net=0
      FREED_KIB=$((FREED_KIB + net))
      freed="net freed $(kib_to_gib "$net") GiB"
    else
      FREED_UNMEASURED=$((FREED_UNMEASURED + 1))
      freed="net freed - GiB, unmeasured"
    fi
    if [ "$earlier" = 1 ]; then
      freed="copy $(gib_or_dash "$kib") GiB, preserved - GiB (preserved in an earlier run), $freed"
    else
      freed="copy $(gib_or_dash "$kib") GiB, preserved $(gib_or_dash "$preserved") GiB, $freed"
    fi
    REMOVAL_REPORT="${REMOVAL_REPORT}REMOVED"$'\t'"$copy"$'\t'"branch $branch at ${head:0:12}, $freed (${REASON})"$'\n'
    log_removal "$copy" "$clone" "$head" "$branch" "$kib" "$preserved" "$REASON" \
      || { FAILED_COUNT=$((FAILED_COUNT + 1)); REMOVAL_REPORT="${REMOVAL_REPORT}FAILED"$'\t'"$copy"$'\t'"it was removed but $REMOVAL_LOG could not be appended"$'\n'; }
  done < <(printf '%s\n' "$COPIES" | awk -F '\t' '$5 == "REAPABLE-PROVEN" || $5 == "REAPABLE-DRIVER"' | LC_ALL=C sort -t "$(printf '\t')" -k4,4r)
  if [ -n "$gone" ]; then
    COPIES=$(printf '%s\n' "$COPIES" | GONE=$gone awk -F '\t' 'BEGIN { n = split(ENVIRON["GONE"], g, "\n"); for (i = 1; i <= n; i++) if (g[i] != "") drop[g[i]] = 1 } !($4 in drop)')
  fi
  if [ -n "$deferred" ]; then
    COPIES=$(printf '%s\n' "$COPIES" | DEFERRED=$deferred LIMIT=$driver_limit awk -F '\t' 'BEGIN { OFS = "\t"; n = split(ENVIRON["DEFERRED"], d, "\n"); for (i = 1; i <= n; i++) if (d[i] != "") defer[d[i]] = 1 } $4 in defer { $5 = "DEFERRED"; $7 = "per-run cap: " ENVIRON["LIMIT"] " locked release slots used; eligible next run" } { print }')
  fi
  if [ -n "$held" ]; then
    COPIES=$(printf '%s\n' "$COPIES" | HELD=$held awk -F '\t' 'BEGIN { OFS = "\t"; n = split(ENVIRON["HELD"], h, "\n"); for (i = 1; i <= n; i++) if (h[i] != "") { split(h[i], kv, "\t"); why[kv[1]] = kv[2] } } $4 in why { $5 = "HELD-LOCKED"; $7 = why[$4] } { print }')
  fi
}

# --- budgets and the one wake ------------------------------------------------

BUDGET_REPORT=
OVER_NOW=
UNKNOWN_NOW=
WAKE_PARTS=

# The five largest measured copies of a budget, "path size GiB CLASS", comma
# joined. check classifies these few copies here, while time remains.
largest_five() {  # <field> <key>
  local rows container pool clone copy class kib out='' scanned=0
  rows=$(printf '%s\n' "$COPIES" | awk -F '\t' -v f="$1" -v k="$2" '$f == k && $6 != "-" { print }' \
    | LC_ALL=C sort -t "$(printf '\t')" -k6,6nr -k4,4 | head -5)
  while IFS=$'\t' read -r container pool clone copy class kib _; do
    [ -n "$copy" ] || continue
    if [ "$class" = UNCLASSIFIED ] && [ "$SCAN_DEADLINE" -gt 0 ] && [ "$(date +%s)" -lt "$SCAN_DEADLINE" ]; then
      CLASSIFY_BOUNDED=1
      [ "$scanned" = 1 ] || { scan_processes; scanned=1; }
      classify "$copy" "$clone" "$pool" "$container"
      CLASSIFY_BOUNDED=0
      class=$CLASS
      [ "$(date +%s)" -lt "$SCAN_DEADLINE" ] || class=UNCLASSIFIED
    fi
    out="$out${out:+, }$copy $(awk -v k="$kib" 'BEGIN { printf "%.2f", k / 1048576 }') GiB $class"
  done <<< "$rows"
  printf '%s' "$out"
}

# Weighs each budget against its measured bytes. OVER_NOW lists "kind:key" for
# every budget that is over, UNKNOWN_NOW the ones that are not provably under
# because a copy went unmeasured, and WAKE_PARTS the wake text of each budget
# that was not already over at the previous run.
evaluate_budgets() {
  local kind key field gib kib total unknown status members text
  BUDGET_REPORT=
  OVER_NOW=
  UNKNOWN_NOW=
  WAKE_PARTS=
  for kind in pool container; do
    if [ "$kind" = pool ]; then field=2; else field=1; fi
    while IFS= read -r key; do
      [ -n "$key" ] && [ "$key" != - ] || continue
      gib=$(budget_gib_for "$kind" "$key")
      members=$(printf '%s\n' "$COPIES" | awk -F '\t' -v f="$field" -v k="$key" '$f == k')
      read -r total unknown <<< "$(printf '%s\n' "$members" | awk -F '\t' '{ if ($6 == "-") u++; else t += $6 } END { printf "%d %d\n", t, u }')"
      if [ "$gib" = off ]; then
        status=off
      else
        kib=$(gib_to_kib "$gib")
        if [ "$total" -gt "$kib" ]; then
          status=over
        elif [ "$unknown" -gt 0 ]; then
          status=unknown
        else
          status=ok
        fi
      fi
      if [ "$gib" = off ]; then
        BUDGET_REPORT="${BUDGET_REPORT}budget $kind $key: $(kib_to_gib "$total") GiB, no budget (off)"
      else
        BUDGET_REPORT="${BUDGET_REPORT}budget $kind $key: $(kib_to_gib "$total") GiB of $gib GiB, $status"
      fi
      [ "$unknown" -eq 0 ] || BUDGET_REPORT="$BUDGET_REPORT ($unknown copies unmeasured)"
      BUDGET_REPORT="$BUDGET_REPORT"$'\n'
      case "$status" in
        over)
          OVER_NOW="$OVER_NOW$kind:$key"$'\n'
          if ! grep -qxF "$kind:$key" < <(printf '%s' "$REC_OVER"); then
            text="$kind $key is over its budget: $(kib_to_gib "$total") GiB against $gib GiB; largest copies: $(largest_five "$field" "$key")"
            [ "$unknown" -eq 0 ] || text="$text; $unknown copies unmeasured"
            WAKE_PARTS="${WAKE_PARTS:+$WAKE_PARTS; }$text"
          fi
          ;;
        unknown) UNKNOWN_NOW="$UNKNOWN_NOW$kind:$key"$'\n' ;;
      esac
    done < <(printf '%s\n' "$COPIES" | awk -F '\t' -v f="$field" 'NF { print $f }' | LC_ALL=C sort -u)
  done
}

# A run that skipped its sizing adds one to the count of skipped runs in a row.
# A cut run writes no completed-scan mark, so nothing gates it to one per
# `interval`; it counts only when a whole `interval` has passed since the time
# the streak was last advanced, which the record keeps. Once the count reaches
# SKIP_WAKE_RUNS, "skip:load" stands over like a budget does and raises its wake
# once; the first run that sizes again ends the streak. The hourly --apply and
# the gated `check` each count about once per `interval`, so 6 runs in a row are
# about 6 intervals, 6 hours at the default.
SKIP_WAKE_RUNS=6
SKIP_RUNS_NOW=
SKIP_COUNTED_NOW=

evaluate_skip() {  # <now>
  local now=$1 runs at
  SKIP_RUNS_NOW=
  SKIP_COUNTED_NOW=
  [ -n "$SKIP_LINE" ] || return 0
  runs=$REC_SKIP_RUNS
  at=$REC_SKIP_AT
  case "$runs" in ''|*[!0-9]*) runs=0 ;; esac
  case "$at" in ''|*[!0-9]*) at= ;; esac
  SKIP_RUNS_NOW=$runs
  SKIP_COUNTED_NOW=$at
  if [ "$SCAN_CUT" != 1 ] || [ -z "$at" ] || [ $((now - at)) -ge "$SCAN_INTERVAL" ] || [ "$now" -lt "$at" ]; then
    SKIP_RUNS_NOW=$((runs + 1))
    SKIP_COUNTED_NOW=$now
  fi
  [ "$SKIP_RUNS_NOW" -ge "$SKIP_WAKE_RUNS" ] || return 0
  OVER_NOW="${OVER_NOW}skip:load"$'\n'
  ! grep -qxF skip:load <<<"$REC_OVER" || return 0
  WAKE_PARTS="${WAKE_PARTS:+$WAKE_PARTS; }$SKIP_LINE on $SKIP_RUNS_NOW runs in a row"
}

# One wake when a copy joins the live copy set, never one per poll. A copy stays
# named in the report while it exists, and its record entry survives a cut scan,
# which cannot prove it gone.
evaluate_live_fact() {
  local path
  LIVE_NESTED_FACT_NEW=0
  LIVE_RECORD_NEW=$(printf '%s' "$LIVE_NESTED_ROWS" | awk -F '\t' 'NF { print $2 }' | LC_ALL=C sort -u)
  if [ "$SCAN_CUT" = 1 ] && [ -n "$REC_LIVE" ]; then
    LIVE_RECORD_NEW=$(printf '%s\n%s\n' "$REC_LIVE" "$LIVE_RECORD_NEW" | sed '/^$/d' | LC_ALL=C sort -u)
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    grep -qxF "$path" < <(printf '%s' "$REC_LIVE") && continue
    LIVE_NESTED_FACT_NEW=1
    return 0
  done <<< "$LIVE_RECORD_NEW"
}

# --- the record and the cache ------------------------------------------------

REC_LAST_SCAN=
REC_OVER=
REC_ERROR=
REC_SKIP_RUNS=
REC_SKIP_AT=
REC_SKIP_LINE=
REC_LIVE=

record_usable() {
  local line
  [ -f "$RECORD" ] && [ ! -L "$RECORD" ] || return 1
  IFS= read -r line < "$RECORD" || return 1
  [ "$line" = "$RECORD_SCHEMA_LINE" ]
}

read_record() {
  REC_LAST_SCAN=
  REC_OVER=
  REC_ERROR=
  REC_SKIP_RUNS=
  REC_SKIP_AT=
  REC_SKIP_LINE=
  REC_LIVE=
  record_usable || return 0
  REC_LAST_SCAN=$(awk -F '\t' '$1 == "last_scan" { print $2; exit }' "$RECORD")
  REC_OVER=$(awk -F '\t' '$1 == "over" { print $2 }' "$RECORD")
  REC_ERROR=$(awk -F '\t' '$1 == "error" { print $2; exit }' "$RECORD")
  REC_SKIP_RUNS=$(awk -F '\t' '$1 == "skip" { print $2; exit }' "$RECORD")
  REC_SKIP_AT=$(awk -F '\t' '$1 == "skip" { print $3; exit }' "$RECORD")
  REC_SKIP_LINE=$(awk -F '\t' '$1 == "skip" { print $4; exit }' "$RECORD")
  REC_LIVE=$(awk -F '\t' '$1 == "live" { print $2 }' "$RECORD")
}

write_atomic() {  # <destination> <content>
  local dest=$1 tmp
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 1
  tmp=$(mktemp "$STATE/.$CHECK_ID.XXXXXX") || return 1
  if ! printf '%s' "$2" > "$tmp" || ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Publishes the record: the budgets over now, plus the recorded ones this run
# could not prove back under. A budget with an unmeasured copy is one, and on a
# cut run every recorded budget is, because a cut scan sees only part of any of
# them. Only a complete run clears a standing budget.
write_record() {  # <last-scan> <error>
  local key content
  content="$RECORD_SCHEMA_LINE"$'\n'
  [ -z "$1" ] || content="$content"$'last_scan\t'"$1"$'\n'
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    content="$content"$'over\t'"$key"$'\n'
  done <<< "$OVER_NOW"
  while IFS= read -r key; do
    case "$key" in pool:*|container:*) ;; *) continue ;; esac
    grep -qxF "$key" < <(printf '%s' "$OVER_NOW") && continue
    if [ "$SCAN_CUT" = 1 ] || grep -qxF "$key" < <(printf '%s' "$UNKNOWN_NOW"); then
      content="$content"$'over\t'"$key"$'\n'
    fi
  done <<< "$REC_OVER"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    content="$content"$'live\t'"$key"$'\n'
  done <<< "$LIVE_RECORD_NEW"
  [ -z "$SKIP_RUNS_NOW" ] || content="$content"$'skip\t'"$SKIP_RUNS_NOW"$'\t'"$SKIP_COUNTED_NOW"$'\t'"$SKIP_LINE"$'\n'
  [ -z "$2" ] || content="$content"$'error\t'"$2"$'\n'
  write_atomic "$RECORD" "$content"
}

# Rewrites the size cache from what this run measured. A cut run also keeps the
# still-fresh lines of the copies it never reached.
write_cache() {
  local keep='' nl=$'\n'
  if [ "$SCAN_CUT" = 1 ] && [ -f "$SIZE_CACHE" ] && [ ! -L "$SIZE_CACHE" ]; then
    keep=$(printf '%s' "$CACHE_NEW" | awk -F '\t' -v now="$CACHE_NOW" -v age="$CACHE_MAX_AGE" '
      pass == 1 { seen[$1] = 1; next }
      !($1 in seen) && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && now - $3 < age { print }' pass=1 - pass=2 "$SIZE_CACHE")
  fi
  [ -z "$keep" ] || keep=$keep$nl
  write_atomic "$SIZE_CACHE" "$CACHE_NEW$keep"
}

# "<copy> (task=<id> age=<age> source=<source>)" per live copy, "; " joined, for
# the first <limit> rows on stdin.
live_nested_entries() {  # <limit>
  awk -F '\t' -v limit="$1" '
    NF { if (++n > limit) exit; printf "%s%s (task=%s age=%s source=%s)", sep, $2, $3, $4, $5; sep = "; " }'
}

# The full report line: every live copy, in scan order.
live_nested_report() {
  [ "$LIVE_NESTED_COUNT" -gt 0 ] || return 0
  printf 'HELD-LIVE-TASK nested copies=%s: %s' "$LIVE_NESTED_COUNT" \
    "$(printf '%s' "$LIVE_NESTED_ROWS" | live_nested_entries "$LIVE_NESTED_COUNT")"
}

# The wake's part of it: the count, a few copies (those the record has not named
# yet first, then the oldest), and where the rest is.
LIVE_WAKE_COPIES=5
live_nested_wake() {
  local shown=$LIVE_NESTED_COUNT
  [ "$LIVE_NESTED_COUNT" -gt 0 ] || return 0
  [ "$shown" -le "$LIVE_WAKE_COPIES" ] || shown=$LIVE_WAKE_COPIES
  printf 'HELD-LIVE-TASK nested copies=%s, %s shown (new first, then oldest): %s; run bin/fm-copy-sweep.sh with no flag for the full HELD-LIVE-TASK line' \
    "$LIVE_NESTED_COUNT" "$shown" \
    "$(printf '%s' "$LIVE_NESTED_ROWS" | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2 \
      | RECORDED="$REC_LIVE" awk -F '\t' '
          BEGIN { n = split(ENVIRON["RECORDED"], r, "\n"); for (i = 1; i <= n; i++) if (r[i] != "") known[r[i]] = 1 }
          NF { if ($2 in known) old[++o] = $0; else print }
          END { for (i = 1; i <= o; i++) print old[i] }' \
      | live_nested_entries "$shown")"
}

# Raises the one wake. `check` prints the line for the watcher to turn into a
# wake; every other mode appends the same `check:` wake itself. Budget details
# retain their cap; the live-copy fact stays one bounded part of the same line.
raise_wake() {  # <mode>
  local line='copy-sweep:'
  [ -n "$WAKE_PARTS" ] || { [ "$LIVE_NESTED_COUNT" -gt 0 ] && [ "$LIVE_NESTED_FACT_NEW" = 1 ]; } || return 0
  if [ -n "$WAKE_PARTS" ]; then
    fm_cap_line_var "copy-sweep: $WAKE_PARTS" "$MAX_LINE"
    line=$FM_LINE_CAP_LINE
  fi
  if [ "$LIVE_NESTED_COUNT" -gt 0 ] && [ "$LIVE_NESTED_FACT_NEW" = 1 ]; then
    line="$line $(live_nested_wake)"
  fi
  if [ "$1" = check ]; then
    printf '%s\n' "$line"
  else
    fm_wake_append check "$CHECK_SHIM" "check: $CHECK_SHIM: $line" || return 1
    printf 'copy-sweep: wake raised: %s\n' "$line"
  fi
}

# --- the report --------------------------------------------------------------

print_report() {  # <mode>
  local class kib line container pool clone copy reason size count
  printf 'copy-sweep: mode=%s containers=%s copies=%s\n' "$1" \
    "$(printf '%s\n' "$COPIES" | awk -F '\t' 'NF { c[$1] = 1 } END { n = 0; for (k in c) n++; print n }')" \
    "$(printf '%s\n' "$COPIES" | awk -F '\t' 'NF { n++ } END { print n + 0 }')"
  [ -z "$SKIP_LINE" ] || printf 'copy-sweep: %s\n' "$SKIP_LINE"
  if [ "$1" = report ] && [ "$LIVE_NESTED_COUNT" -gt 0 ]; then
    printf 'copy-sweep: %s\n' "$(live_nested_report)"
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r container pool clone copy class kib reason <<< "$line"
    if [ "$kib" = - ]; then size='? GiB'; else size="$(kib_to_gib "$kib") GiB"; fi
    printf '%s\t%s\t%s\t%s\n' "$class" "$size" "$copy" "$reason"
  done < <(printf '%s\n' "$COPIES" | LC_ALL=C sort -t "$(printf '\t')" -k4,4)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '%s\n' "$line"
  done <<< "$REMOVAL_REPORT"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf 'note: %s\n' "$line"
  done <<< "$NOTES"
  [ "$SCAN_CUT" != 1 ] || printf 'note: the scan stopped at its time bound; unmeasured copies show ? GiB\n'
  for class in REAPABLE-PROVEN REAPABLE-DRIVER PENDING-DRIVER WAITING DEFERRED HELD-LIVE-TASK HELD-LOCKED HELD-UNPUSHED HELD-DIRTY ORPHAN-NO-RECORD; do
    count=$(printf '%s\n' "$COPIES" | awk -F '\t' -v c="$class" '$5 == c { n++ } END { print n + 0 }')
    printf 'summary: %s=%s\n' "$class" "$count"
  done
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '%s\n' "$line"
  done <<< "$BUDGET_REPORT"
  if [ "$1" = report ]; then
    printf 'regenerable: %s GiB in %s proven copies, %s proven copies not sized\n' "$(kib_to_gib "$REGENERABLE_KIB")" "$REGENERABLE_COPIES" "$REGENERABLE_UNMEASURED"
  fi
  if [ "$1" = apply ]; then
    printf 'sizes: %s scanned copies unmeasured, %s removed copies unmeasured\n' "$SCANNED_UNMEASURED" "$FREED_UNMEASURED"
    printf 'copies=%s GiB=%s reaped=%s freed=%s\n' "$SCANNED_COUNT" "$(kib_to_gib "$SCANNED_KIB")" "$REMOVED_COUNT" "$(kib_to_gib "$FREED_KIB")"
  fi
}

# --- arm and disarm ----------------------------------------------------------

SHIM_TMP=
ARM_BACKUP=

shim_write() {  # <wanted-bytes> <state-device>
  local want=$1 device=$2
  fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" || return 1
  if [ -e "$CHECK_SHIM" ] && [ "$(fm_pr_file_mode "$CHECK_SHIM")" = 700 ] \
    && [ "$(cat "$CHECK_SHIM" 2>/dev/null)" = "$want" ]; then
    return 0
  fi
  SHIM_TMP=$(umask 077; mktemp "$STATE/.$CHECK_ID-shim.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$want" > "$SHIM_TMP" \
    || ! chmod 0700 "$SHIM_TMP" \
    || ! fm_pr_private_file_valid "$SHIM_TMP" 700 "$device" \
    || ! fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" \
    || ! mv -f -- "$SHIM_TMP" "$CHECK_SHIM"; then
    rm -f -- "$SHIM_TMP"
    SHIM_TMP=
    return 1
  fi
  SHIM_TMP=
  fm_pr_private_file_valid "$CHECK_SHIM" 700 "$device"
}

shim_backup() {  # <state-device>
  local device=$1 tmp
  tmp=$(umask 077; mktemp "$STATE/.$CHECK_ID-shim.XXXXXX" 2>/dev/null) || return 1
  if ! cat "$CHECK_SHIM" > "$tmp" 2>/dev/null \
    || ! chmod 0700 "$tmp" \
    || ! fm_pr_private_file_valid "$tmp" 700 "$device"; then
    rm -f -- "$tmp"
    return 1
  fi
  printf '%s\n' "$tmp"
}

arm_rollback() {
  [ -z "$SHIM_TMP" ] || rm -f -- "$SHIM_TMP"
  SHIM_TMP=
  if [ -n "$ARM_BACKUP" ]; then
    mv -f -- "$ARM_BACKUP" "$CHECK_SHIM" 2>/dev/null || rm -f -- "$ARM_BACKUP"
    ARM_BACKUP=
    if fm_custom_check_registered "$STATE" "$CHECK_ID"; then
      return 0
    fi
  fi
  rm -f -- "$CHECK_SHIM" "$CHECK_TRUST"
}

arm_failed() {  # <message>
  trap - HUP INT TERM
  arm_rollback
  fail "$1"
}

arm() {
  local state_device home want
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail "state directory is unavailable"
  case "$FM_HOME" in
    /*) home=$FM_HOME ;;
    *) home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || fail "cannot resolve FM_HOME $FM_HOME" ;;
  esac
  state_device=$(fm_pr_file_device "$STATE") || fail "state directory is unavailable"
  want=$(printf '%s\n' \
    '#!/usr/bin/env bash' \
    "export FM_HOME=$(printf '%q' "$home")" \
    "exec $(printf '%q' "$PROC_BUDGET_BIN") -- $(printf '%q' "$SCRIPT_DIR/fm-copy-sweep.sh") check")
  ARM_BACKUP=
  if [ -f "$CHECK_SHIM" ] && [ ! -L "$CHECK_SHIM" ]; then
    ARM_BACKUP=$(shim_backup "$state_device") || fail "could not save the existing check shim"
  fi
  trap 'arm_failed "arming was interrupted"' HUP INT TERM
  shim_write "$want" "$state_device" || arm_failed "check shim path is unavailable"
  FM_HOME="$home" "$REGISTER_BIN" "$CHECK_ID" >/dev/null || arm_failed "could not register the check shim"
  trap - HUP INT TERM
  [ -z "$ARM_BACKUP" ] || rm -f -- "$ARM_BACKUP"
  ARM_BACKUP=
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
}

disarm() {
  rm -f -- "$CHECK_SHIM" "$CHECK_TRUST" "$RECORD"
  fm_check_stop_episode_clear "$STATE" "$CHECK_ID"
  printf 'disarmed: state/%s.check.sh\n' "$CHECK_ID"
}

# --- main --------------------------------------------------------------------

LOCK_HELD=0
release_lock() {
  [ "$LOCK_HELD" = 1 ] || return 0
  fm_lock_release "$SWEEP_LOCK"
  LOCK_HELD=0
}

run_sweep() {  # report|apply|check
  local mode=$1 cap now rc=0
  if ! load_config; then
    if [ "$mode" = check ]; then
      read_record
      if [ "$REC_ERROR" != "$CONFIG_ERROR" ]; then
        printf 'copy-sweep: %s\n' "$CONFIG_ERROR"
        OVER_NOW=$REC_OVER
        SKIP_LINE=$REC_SKIP_LINE
        SKIP_RUNS_NOW=$REC_SKIP_RUNS
        SKIP_COUNTED_NOW=$REC_SKIP_AT
        LIVE_RECORD_NEW=$REC_LIVE
        write_record "$REC_LAST_SCAN" "$CONFIG_ERROR" || true
      fi
      return 0
    fi
    fail "$CONFIG_ERROR" 2
  fi
  if [ "$mode" != report ]; then
    if ! fm_lock_try_acquire "$SWEEP_LOCK"; then
      [ "$mode" = check ] || printf 'copy-sweep: another sweep holds %s; nothing was done\n' "$SWEEP_LOCK"
      return 0
    fi
    LOCK_HELD=1
    trap 'stop_plan; release_lock' EXIT
    trap 'stop_plan; release_lock; exit 1' HUP INT TERM
  fi
  read_record
  now=$(now_epoch)
  if [ "$mode" = check ]; then
    case "$REC_LAST_SCAN" in
      ''|*[!0-9]*) ;;
      *) [ $((now - REC_LAST_SCAN)) -ge "$SCAN_INTERVAL" ] || [ $((now - REC_LAST_SCAN)) -lt 0 ] || return 0 ;;
    esac
  fi
  SIZING=1
  load_allows_sizing || SIZING=0
  SCAN_DEADLINE=0
  if [ "$mode" = check ]; then
    # The watcher runs a check under FM_CHECK_TIMEOUT; stay clear of it.
    cap=${FM_CHECK_TIMEOUT:-30}
    case "$cap" in *[!0-9]*) cap=30 ;; esac
    cap=$(( 10#$cap - 5 ))
    [ "$cap" -ge 1 ] || cap=1
    SCAN_DEADLINE=$(( $(date +%s) + cap ))
  fi
  APPLY=0
  [ "$mode" != apply ] || APPLY=1
  # Report/check inspect real copies without refreshing their Git indexes.
  [ "$APPLY" = 1 ] || export GIT_OPTIONAL_LOCKS=0
  scan "$mode"
  [ "$mode" = report ] || evaluate_live_fact
  REMOVAL_REPORT=
  if [ "$mode" = apply ]; then
    apply_removals
    [ "$FAILED_COUNT" -eq 0 ] || rc=1
  fi
  evaluate_budgets
  evaluate_skip "$now"
  if [ "$mode" != report ]; then
    write_cache || { echo "fm-copy-sweep: could not write $SIZE_CACHE" >&2; rc=1; }
    if ! raise_wake "$mode"; then
      echo "fm-copy-sweep: could not raise the notification; the record was left so the next run raises it" >&2
      return 1
    fi
    if [ "$SCAN_CUT" = 1 ]; then
      write_record "$REC_LAST_SCAN" "" || rc=1
    else
      write_record "$now" "" || { echo "fm-copy-sweep: could not write $RECORD" >&2; rc=1; }
    fi
  fi
  [ "$mode" = check ] || print_report "$mode"
  return "$rc"
}

case "${1:-}" in
  '')
    [ "$#" -le 1 ] || { usage >&2; exit 2; }
    run_sweep report
    exit $?
    ;;
  --apply)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    run_sweep apply
    exit $?
    ;;
  check)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    run_sweep check
    exit $?
    ;;
  arm)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    arm
    ;;
  disarm)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    disarm
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
