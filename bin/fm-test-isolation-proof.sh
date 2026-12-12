#!/usr/bin/env bash
# fm-test-isolation-proof.sh - bounded concurrent isolation proofs for portable
# behavior-test candidates and selected runner families.
#
# This is the single owner of the proven portable candidate set, the reusable
# concurrent proof run, and its isolation checks. Production portable CI shards,
# bounded local fm-test-run.sh --jobs admission, and family worker caps are owned
# by bin/fm-test-run.sh (docs/fm-test-portable-shards.md).
#
# It does NOT compose production CI shard membership; fm-test-run.sh owns that
# partition. The default portable pool excludes real Herdr, real default-server
# tmux, watcher lock races, AFK, live harnesses, and GUI backends. A named family
# pool instead runs that family's exact membership and inherits its prerequisites.
#
# Usage:
#   fm-test-isolation-proof.sh [--pool <name>] [--jobs N] [--json path] [--list]
#   fm-test-isolation-proof.sh --list-exclusions
#   fm-test-isolation-proof.sh -h | --help
#
# Options:
#   --pool NAME  candidate pool: "portable" (default, this harness's own curated
#                set) or a bin/fm-test-run.sh family name, to prove a stateful
#                family that stays serial on CI but may earn bounded local
#                concurrency. bin/fm-test-run.sh's list_concurrent_safe_families
#                records which families passed.
#   --jobs N     max concurrent workers (default: 4; min 1)
#   --json path  write a pool-scoped machine-readable proof artifact after the
#                run; fm_test_run_jobs_enabled is true only for a successful
#                run whose observed peak concurrency (more than one candidate
#                actually running together) equals --jobs, or the candidate
#                count when that is smaller, within that pool's recorded
#                admission cap
#   --list       print the proven candidate paths (one per line) and exit 0
#   --list-exclusions
#                print basename + reason for scripts deliberately kept serial
#                relative to the scout-proposed parallel pool, then exit 0
#   -h, --help   print this header
#
# Before it starts, the proof takes min(--jobs, candidates, pool size) passes of the host-wide CPU
# pool (docs/cpu-pass-pool.md) for its whole run and runs that many workers; a proof
# already inside a pass takes none and runs at most that many. The concurrency it
# prints and records as concurrency is the peak it OBSERVED: the most candidates that were running
# together, measured over each candidate's OWN run. A watcher samples, about every millisecond, two
# facts: the candidate's own bash process has started its script (a mark made through BASH_ENV,
# which is then restored, so after any launcher or lease wait) and that process itself still holds
# a POSIX record lock it took before exec (such a lock survives exec, is never inherited by a child,
# and goes when the process exits or closes the file). The first and last samples where both hold
# bound a stretch inside the candidate's own run, so a child it leaves behind extends nothing; two
# candidates count as together only when one's first sample falls inside the other's stretch, and
# a candidate never sampled counts toward no overlap (the plan, which is never more than the candidates,
# passes and --jobs, is printed as planned=). Without python3 nothing is watched, and when the bash
# found on PATH is itself a shell script (a launcher that may wait) nothing is marked; then the proof
# claims no concurrency above one. A one-candidate
# proof records one, a contended reservation records what really overlapped, and --jobs of any
# length is clamped to the plan. When
# the reservation it runs inside exports its tokens (FM_CPU_PASS_TOKENS), each worker leases
# its share of them (the marker divided among the workers), so the workers of sibling proofs
# under one reservation never exceed the passes held and a candidate's nested runner does
# not fan out; with only a marker (no tokens) each worker inherits that share as its marker.
# A proof that holds no pass leaves its workers FM_CPU_PASS_HELD=0 (degraded) or unset, and
# never invents a reservation. A proof that cannot use the pool (its pool helper or python3
# unusable, fresh or inside a reservation whose tokens it cannot lease) runs its candidates
# without a pass or a lease and says so once (docs/cpu-pass-pool.md rule 7). The lease's own
# notices (waits, degradation) are kept apart from the candidate's output and relayed to this
# proof's stderr, so they never stand in front of a candidate's skip: line.
#
# Isolation contract for each concurrent worker:
#   - distinct mode-0700 temporary root under a proof-owned parent
#   - TMPDIR/TMP point only at that root so mktemp/fm_test_tmproot stay private
#   - ambient FM_HOME / FM_*_OVERRIDE cleared so no shared home is reused
#   - no global git config mutation (snapshot before/after)
#   - no production sharding and no retry-until-green
#
# Markers (stdout):
#   FM_ISOLATION_BEGIN <iso8601> planned=<n> candidates=<n>
#   FM_ISOLATION_CANDIDATE_BEGIN <iso8601> <script> worker=<i>
#   FM_ISOLATION_CANDIDATE_END <iso8601> <script> exit=<code> duration_ms=<n> worker=<i>
#   FM_ISOLATION_SUMMARY total=<n> failed=<n> concurrency=<n> planned=<n> duration_ms=<n>
#
# Exit status is the aggregate of candidate exits: non-zero if any candidate
# fails, gate-skips (first meaningful line matching ^skip:), if isolation checks
# fail, or if the candidate set is empty. A gate skip names the pool, candidate,
# and missing prerequisite and cannot admit concurrency. A script that fails
# only under concurrency must be removed from the candidate set and investigated;
# this harness never retries a failure into green.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
ORIGINAL_ARGS=("$@")

JOBS=4
JSON_PATH=
LIST_ONLY=0
LIST_EXCLUSIONS=0
POOL=portable

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-isolation-proof: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-isolation-proof: %s\n' "$*" >&2
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

# Serial exclusions relative to the scout-proposed parallel pool (pure units,
# fake backends, private git fixtures, stubbed network). Reasons are audit
# evidence; do not re-add a basename without clearing its reason.
exclusion_reason() {
  case "$1" in
    fm-test-isolation-proof.test.sh)
      printf '%s\n' 'isolation-proof harness contract itself; must not re-enter concurrent matrix'
      ;;
    fm-backend-tmux-smoke.test.sh)
      printf '%s\n' 'real tmux on a private socket; keep exclusive of default-server contention class'
      ;;
    fm-backend.test.sh)
      printf '%s\n' 'old-vs-new main checkout diff fixture; gray-zone concurrent git/worktree cost'
      ;;
    fm-spawn-dispatch-profile.test.sh|fm-spawn-worktree-settle.test.sh|fm-trace-context-spawn.test.sh)
      printf '%s\n' 'real isolated git worktrees plus spawn settle loops; gray zone until dedicated proof'
      ;;
    fm-pr-check-security.test.sh)
      printf '%s\n' 'watcher lock / migration / poll security surface; intentional shared-lock class'
      ;;
    fm-teardown.test.sh|fm-teardown-pool.test.sh|fm-teardown-cleanup.test.sh|fm-teardown-real-treehouse.test.sh)
      printf '%s\n' 'landed-work + lock-race teardown matrix; keep serial with forge/git stress peers'
      ;;
    fm-herdr-session-cleanup.test.sh)
      printf '%s\n' 'session-start task/presentation lock matrix; keep serial until dedicated concurrent proof'
      ;;
    fm-daemon.test.sh|fm-guard-stale-banner.test.sh|fm-pi-watch-extension.test.sh|\
    fm-supervision-events.test.sh|fm-turnend-guard.test.sh|fm-wake-daemon-lifecycle-e2e.test.sh|\
    fm-wake-queue.test.sh|fm-watch-checkpoint.test.sh|fm-watch-triage.test.sh|\
    fm-watch-triage-waits.test.sh|fm-watch-triage-waits-declared.test.sh|\
    fm-watch-triage-waits-pauses.test.sh|fm-watch-triage-waits-away.test.sh|\
    fm-watcher-lock.test.sh)
      printf '%s\n' 'watcher/wake/lock family; intentional process locks and daemon races'
      ;;
    fm-afk-inject-e2e.test.sh|fm-afk-return.test.sh|fm-afk-inject-herdr-e2e.test.sh|\
    fm-afk-launch.test.sh)
      printf '%s\n' 'AFK lifecycle / inject path; exclusive daemon and pane control'
      ;;
    fm-afk-pi-herdr-return-e2e.test.sh|\
    fm-codex-continuity-live-e2e.test.sh|fm-grok-continuity-live-e2e.test.sh|\
    fm-opencode-primary-live-e2e.test.sh|fm-pi-primary-live-e2e.test.sh|\
    fm-quota-array-dispatch-live-e2e.test.sh|fm-send-secondmate-marker-herdr-e2e.test.sh|\
    fm-sessionstart-instruction-refresh-live-e2e.test.sh)
      printf '%s\n' 'live harness opt-in; never default parallel CI'
      ;;
    fm-backend-autodetect-smoke.test.sh|fm-backend-herdr-eventwait-smoke.test.sh|\
    fm-backend-herdr-presentation-e2e.test.sh|fm-backend-herdr-prune-safety-e2e.test.sh|\
    fm-backend-herdr-respawn-idem-e2e.test.sh|fm-backend-herdr-smoke.test.sh|\
    fm-backend-herdr-agent-exit-shell-e2e.test.sh|\
    fm-backend-herdr-workspace-per-home-e2e.test.sh|fm-herdr-session-cleanup-e2e.test.sh)
      printf '%s\n' 'real Herdr-gated; Herdr lane is a later phase'
      ;;
    fm-backend-cmux.test.sh|fm-backend-cmux-smoke.test.sh)
      printf '%s\n' 'cmux GUI backend; never parallel with another cmux mutator'
      ;;
    fm-backend-zellij.test.sh|fm-backend-zellij-smoke.test.sh)
      printf '%s\n' 'zellij optional backend; keep out of pure parallel pool'
      ;;
    fm-backend-orca.test.sh)
      printf '%s\n' 'orca backend surface; keep serial until dedicated isolation proof'
      ;;
    *)
      return 1
      ;;
  esac
}

# Exact candidate set from the archived concurrent proof. Adding or removing a
# path requires a new audit and proof archive.
list_parallel_candidates() {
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

list_exclusions_for_report() {
  local base reason
  # Stable report of known serial reasons for the scout-proposed pool classes.
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    if reason=$(exclusion_reason "$base"); then
      printf '%s\t%s\n' "$base" "$reason"
    fi
  done <<'EOF'
fm-test-isolation-proof.test.sh
fm-backend-tmux-smoke.test.sh
fm-backend.test.sh
fm-spawn-dispatch-profile.test.sh
fm-spawn-worktree-settle.test.sh
fm-trace-context-spawn.test.sh
fm-pr-check-security.test.sh
fm-teardown.test.sh
fm-teardown-pool.test.sh
fm-teardown-cleanup.test.sh
fm-teardown-real-treehouse.test.sh
fm-watcher-lock.test.sh
fm-watch-triage-waits.test.sh
fm-watch-triage-waits-declared.test.sh
fm-watch-triage-waits-pauses.test.sh
fm-watch-triage-waits-away.test.sh
fm-wake-queue.test.sh
fm-afk-inject-e2e.test.sh
fm-backend-herdr-smoke.test.sh
fm-backend-cmux-smoke.test.sh
fm-pi-primary-live-e2e.test.sh
fm-quota-array-dispatch-live-e2e.test.sh
EOF
}

dir_mode() {
  local path=$1
  if /usr/bin/stat -f %Lp "$path" >/dev/null 2>&1; then
    /usr/bin/stat -f %Lp "$path"
  else
    stat -c %a "$path"
  fi
}

global_git_snapshot() {
  # Empty string when no global config is present or git cannot read it.
  git config --global --list 2>/dev/null | LC_ALL=C sort || true
}

detect_gate_skip() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) printf '%s\n' "$first" ;;
    *) return 1 ;;
  esac
}

write_json_artifact() {
  local out=$1 started=$2 finished=$3 run_id=$4 total=$5 failed=$6 concurrency=$7 duration=$8 records=$9 pool=${10} jobs_enabled=${11} planned=${12} requested=${13}
  python3 - "$out" "$started" "$finished" "$run_id" "$total" "$failed" "$concurrency" "$duration" "$records" "$pool" "$jobs_enabled" "$planned" "$requested" <<'PY'
import json, sys
out, started, finished, run_id, total, failed, concurrency, duration, records_path, pool, jobs_enabled, planned, requested = sys.argv[1:14]
scripts = []
with open(records_path, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        path, exit_s, dur_s, worker = line.split("\t")
        scripts.append({
            "path": path,
            "exit": int(exit_s),
            "duration_ms": int(dur_s),
            "worker": int(worker),
        })
scripts.sort(key=lambda s: s["path"])
doc = {
    "run_id": run_id,
    "started_at": started,
    "finished_at": finished,
    "kind": "isolation-proof",
    "pool": pool,
    "concurrency": int(concurrency),
    "planned_concurrency": int(planned),
    "requested_jobs": requested,
    "summary": {
        "total": int(total),
        "failed": int(failed),
        "duration_ms": int(duration),
    },
    "scripts": scripts,
    "production_sharding_enabled": False,
    "fm_test_run_jobs_enabled": jobs_enabled == "1",
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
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
    --pool)
      [ "$#" -gt 1 ] || die "--pool requires a name (portable, or a family name)"
      POOL=$2
      shift 2
      ;;
    --pool=*)
      POOL=${1#--pool=}
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-exclusions)
      LIST_EXCLUSIONS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      die "unexpected argument: $1 (this harness owns its candidate set)"
      ;;
  esac
done

case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
# A decimal string of any length: leading zeros are dropped and every later comparison is a length-then-text
# comparison (smaller_number), so a huge --jobs never reaches shell arithmetic.
while [ "${JOBS#0}" != "$JOBS" ]; do
  JOBS=${JOBS#0}
done
[ -n "$JOBS" ] || die "--jobs must be >= 1"

if [ "$LIST_EXCLUSIONS" -eq 1 ]; then
  list_exclusions_for_report
  exit 0
fi

# The portable pool is this harness's own curated set. A family pool proves a
# stateful family that stays serial on CI but may earn bounded local
# concurrency; bin/fm-test-run.sh's list_concurrent_safe_families records which
# families passed. Membership stays empirical: a family that fails here is not
# admitted, and this harness never retries a failure into green.
pool_candidates() {
  case "$POOL:$LIST_ONLY" in
    portable:1)
      list_parallel_candidates
      ;;
    portable:0)
      "$ROOT/bin/fm-test-run.sh" --list-scheduled --proven-isolated
      ;;
    *:1)
      "$ROOT/bin/fm-test-run.sh" --list --family "$POOL" --no-inherited \
        || die "--pool $POOL is not a known family (see bin/fm-test-run.sh --list-families)"
      ;;
    *)
      "$ROOT/bin/fm-test-run.sh" --list-scheduled --family "$POOL" --no-inherited \
        || die "--pool $POOL is not a known family (see bin/fm-test-run.sh --list-families)"
      ;;
  esac
}

set +e
candidate_output=$(pool_candidates)
pool_rc=$?
set -e
[ "$pool_rc" -eq 0 ] || exit "$pool_rc"

CANDIDATES=()
while IFS= read -r s; do
  [ -n "$s" ] || continue
  CANDIDATES+=("$s")
done < <(printf '%s\n' "$candidate_output" | awk '!seen[$0]++')

if [ "$LIST_ONLY" -eq 1 ]; then
  for s in "${CANDIDATES[@]+"${CANDIDATES[@]}"}"; do
    printf '%s\n' "$s"
  done
  exit 0
fi

[ "${#CANDIDATES[@]}" -gt 0 ] || die "candidate set is empty; refusing isolation proof"

for s in "${CANDIDATES[@]}"; do
  [ -f "$s" ] || die "candidate not found: $s"
done

# The proof holds min(--jobs, pool size) passes of the host-wide CPU pool
# (docs/cpu-pass-pool.md) for its whole run, taken before its clock starts. A proof
# already inside a pass takes none and runs at most that many workers; without the
# pool tool or python3 it runs without a pass.
REQUESTED_JOBS=$JOBS

# The smaller of two non-negative decimal strings, whatever their length: no shell arithmetic, so no overflow.
smaller_number() {  # <a> <b>
  local a=$1 b=$2
  while [ "${a#0}" != "$a" ]; do a=${a#0}; done
  while [ "${b#0}" != "$b" ]; do b=${b#0}; done
  if [ "${#a}" -lt "${#b}" ] || { [ "${#a}" -eq "${#b}" ] && [[ "x$a" < "x$b" ]]; }; then
    printf '%s\n' "${a:-0}"
  else
    printf '%s\n' "${b:-0}"
  fi
}

# The proof never claims more concurrency than it can run: with fewer candidates than --jobs it runs, takes passes for,
# prints and records one worker per candidate, for a --jobs value of any length.
JOBS=$(smaller_number "$JOBS" "${#CANDIDATES[@]}")
CANDIDATE_JOBS=$JOBS
CANDIDATE_MARKER=
LEASE_CANDIDATES=0
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  case "$FM_CPU_PASS_HELD" in
    ''|*[!0-9]*)
      log "FM_CPU_PASS_HELD must be a nonnegative decimal integer"
      exit 125 ;;
  esac
  inherited_passes=$FM_CPU_PASS_HELD
  while [ "${inherited_passes#0}" != "$inherited_passes" ]; do
    inherited_passes=${inherited_passes#0}
  done
  if [ -z "$inherited_passes" ]; then
    CANDIDATE_MARKER=0
  else
    if [ "$(smaller_number "$JOBS" "$inherited_passes")" != "$JOBS" ]; then
      log "reducing --jobs $JOBS to inherited FM_CPU_PASS_HELD=$inherited_passes"
      JOBS=$inherited_passes
    fi
    CANDIDATE_MARKER=$inherited_passes
    if [ "${#inherited_passes}" -le 6 ] && [ "${#JOBS}" -le 6 ]; then
      CANDIDATE_MARKER=$((inherited_passes / JOBS))
    fi
    # A holder that exported the tokens of its reservation is the one reservation of every worker under it:
    # each candidate leases its share of those tokens, so the workers of sibling proofs never exceed the passes held.
    if [ -n "${FM_CPU_PASS_TOKENS:-}" ] && [ -d "$FM_CPU_PASS_TOKENS" ]; then
      if [ ! -x "$ROOT/bin/fm-cpu-pass.sh" ] || [ ! -r "$ROOT/bin/fm-cpu-pass.py" ]; then
        log "running its candidates without leasing from its reservation: the pool helper is missing beside this proof"
      elif ! command -v python3 >/dev/null 2>&1; then
        log "running its candidates without leasing from its reservation: python3 not found"
      else
        LEASE_CANDIDATES=1
      fi
    fi
  fi
elif [ -x "$ROOT/bin/fm-cpu-pass.sh" ] && [ -r "$ROOT/bin/fm-cpu-pass.py" ] \
  && pool_size=$("$ROOT/bin/fm-cpu-pass.sh" size 2>/dev/null) \
  && [[ "$pool_size" =~ ^[1-9][0-9]{0,5}$ ]]; then
  passes=$JOBS
  if [ "${#JOBS}" -gt 6 ] || [ "$JOBS" -gt "$pool_size" ]; then
    passes=$pool_size
  fi
  exec "$ROOT/bin/fm-cpu-pass.sh" run --passes "$passes" --label "fm-test-isolation-proof --pool $POOL" -- \
    "$ROOT/bin/fm-test-isolation-proof.sh" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
elif [ -x "$ROOT/bin/fm-cpu-pass.sh" ] && [ -r "$ROOT/bin/fm-cpu-pass.py" ]; then
  if command -v python3 >/dev/null 2>&1; then
    log "running without a CPU pass: the pool helper did not report a usable pool size"
  else
    log "running without a CPU pass: python3 not found"
  fi
fi

PROOF_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-isolation-proof.XXXXXX")
chmod 0700 "$PROOF_ROOT" || die "could not chmod 0700 proof root $PROOF_ROOT"
RECORDS="$PROOF_ROOT/records.tsv"
: >"$RECORDS"
trap 'rm -rf "$PROOF_ROOT"' EXIT

GIT_BEFORE=$(global_git_snapshot)
RUN_STARTED_ISO=$(now_iso)
RUN_STARTED_MS=$(now_ms)
RUN_ID="fm-isolation-${RUN_STARTED_MS}-$$"
TOTAL=${#CANDIDATES[@]}
FAILED=0
AGG_RC=0

printf 'FM_ISOLATION_BEGIN %s planned=%s candidates=%s\n' \
  "$RUN_STARTED_ISO" "$JOBS" "$TOTAL"

# Worker state arrays parallel to CANDIDATES indices (1-based worker labels).
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
ACTIVE_WORKERS=0

wait_one_slot() {
  local slot=$1 pid idx work rc duration script mode gate_skip
  pid=${WORKER_PIDS[$slot]}
  idx=${WORKER_IDX[$slot]}
  unset 'WORKER_PIDS[slot]'
  unset 'WORKER_IDX[slot]'
  ACTIVE_WORKERS=$((ACTIVE_WORKERS - 1))
  set +e
  wait "$pid"
  set -e
  work="$PROOF_ROOT/w$idx"
  script=${CANDIDATES[$((idx - 1))]}
  if [ -s "$work/out/lease" ]; then
    sed "s|^|fm-test-isolation-proof: candidate $idx lease: |" "$work/out/lease" >&2 || true
  fi
  rc=$(cat "$work/out/exit" 2>/dev/null || echo 1)
  duration=$(cat "$work/out/duration_ms" 2>/dev/null || echo 0)
  if [ "$rc" -eq 0 ] && gate_skip=$(detect_gate_skip "$work/out/output"); then
    rc=1
    log "pool $POOL candidate gate-skipped without proving concurrency: $script: $gate_skip"
  fi
  printf 'FM_ISOLATION_CANDIDATE_END %s %s exit=%s duration_ms=%s worker=%s\n' \
    "$(now_iso)" "$script" "$rc" "$duration" "$idx"
  printf '%s\t%s\t%s\t%s\n' "$script" "$rc" "$duration" "$idx" >>"$RECORDS"
  if [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    AGG_RC=1
    log "candidate failed: $script exit=$rc"
    if [ -s "$work/out/output" ]; then
      log "--- output ($script) ---"
      tail -n 40 "$work/out/output" >&2 || true
    fi
  fi
  # Isolation: worker root must remain mode 0700 and under the proof parent.
  mode=$(dir_mode "$work")
  case "$mode" in
    700|0700) ;;
    *)
      log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
      AGG_RC=1
      FAILED=$((FAILED + 1))
      ;;
  esac
  case "$work" in
    "$PROOF_ROOT"/*) ;;
    *)
      log "isolation failure: worker root escaped proof parent: $work"
      AGG_RC=1
      ;;
  esac
}

worker_pid_is_running() {
  local want=$1 running inventory="$PROOF_ROOT/running-pids"
  jobs -r -p >"$inventory"
  while IFS= read -r running; do
    [ "$running" = "$want" ] && return 0
  done <"$inventory"
  return 1
}

wait_one_completed_slot() {
  local slot work
  while :; do
    for slot in "${!WORKER_PIDS[@]}"; do
      work="$PROOF_ROOT/w${WORKER_IDX[$slot]}"
      if [ -f "$work/out/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
        wait_one_slot "$slot"
        return
      fi
    done
    sleep 0.01
  done
}

# Each candidate's own run interval (F3, Main 1750 item 2). The stamp shell execs a small python3 step that
# takes a POSIX record lock (lockf) on the candidate's alive.lock and then execs the candidate's bash in the
# same process: the lock survives exec, belongs to that process alone (a forked child never inherits it), and
# goes when the process exits or closes the file. BASH_ENV, set by that step only for the candidate's real bash, marks
# the start in that process (then restores the caller's BASH_ENV). One watcher per proof
# records the start after it sees that mark, and as the end the last moment at which it read the clock and then
# found the lock still held. Both stamps therefore lie inside the candidate process's own run; a candidate the
# watcher never saw running gets no interval and no overlap, and a candidate that drops the lock early only
# shortens its interval.
WATCH=0
if command -v python3 >/dev/null 2>&1; then
  WATCH=1
fi
STAMP_ENV="$PROOF_ROOT/stamp-env.sh"
cat >"$STAMP_ENV" <<'ENV'
# Read by the candidate's own bash before its script (STAMP_LOCK sets BASH_ENV only for that exec). It marks the start in
# that process only (the same pid as the stamp shell, through exec), then restores the caller's BASH_ENV.
if [ "$$" = "${FM_ISOLATION_STAMP_PID:-}" ] && [ -n "${FM_ISOLATION_STAMP_DIR:-}" ]; then
  [ -e "$FM_ISOLATION_STAMP_DIR/started" ] || : >"$FM_ISOLATION_STAMP_DIR/started"
fi
if [ -n "${FM_ISOLATION_PRIOR_BASH_ENV+x}" ]; then
  BASH_ENV=$FM_ISOLATION_PRIOR_BASH_ENV
else
  unset BASH_ENV
fi
unset FM_ISOLATION_STAMP_DIR FM_ISOLATION_STAMP_PID FM_ISOLATION_PRIOR_BASH_ENV
if [ -n "${BASH_ENV:-}" ]; then
  # shellcheck disable=SC1090 # the caller's own BASH_ENV, read as bash would have read it
  . "$BASH_ENV"
fi
ENV
STAMP_LOCK="$PROOF_ROOT/stamp-lock.py"
cat >"$STAMP_LOCK" <<'PY'
"""Take the candidate's liveness lock, then exec its bash in this same process: argv = lock path, script, BASH_ENV file."""
import fcntl, os, shutil, sys
lock_path, script, stamp_env = sys.argv[1:4]
low = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
fd = os.dup2(low, 203)  # a high descriptor a test script does not reuse; the low one closes BEFORE the lock is taken,
os.close(low)           # because closing any descriptor of the file would release a POSIX record lock
fcntl.lockf(fd, fcntl.LOCK_EX)
os.set_inheritable(fd, True)
# The start is marked only when the bash found on PATH is a real bash: a launcher script run by a shell would read
# BASH_ENV in this same process before it hands over (perhaps after a wait), so then nothing is marked and the
# candidate counts toward no overlap. BASH_ENV is set only here, so a shell that runs python3 (a shim) never reads it.
mark = False
found = shutil.which('bash')
if found:
    try:
        with open(found, 'rb') as handle:
            head = handle.readline(256)
        shells = (b'bash', b'sh')
        mark = not head.startswith(b'#!') or not any(os.path.basename(word) in shells for word in head[2:].split())
    except OSError:
        mark = False
if mark:
    os.environ['BASH_ENV'] = stamp_env
os.execvp('bash', ['bash', script])
PY
# $1 candidate, $2 its out directory, $3 the BASH_ENV stamp file, $4 1 when the run is watched, $5 the lock step.
# shellcheck disable=SC2016 # The stamp shell is single-quoted on purpose: the inner bash, not this script, expands it.
STAMP_SHELL='exec 3>&-
if [ "$4" != 1 ]; then exec bash "$1"; fi
if [ -n "${BASH_ENV+x}" ]; then export FM_ISOLATION_PRIOR_BASH_ENV="$BASH_ENV"; else unset FM_ISOLATION_PRIOR_BASH_ENV; fi
export FM_ISOLATION_STAMP_DIR="$2" FM_ISOLATION_STAMP_PID=$$
exec python3 "$5" "$2/alive.lock" "$1" "$3"'

WATCHER_PID=
start_watcher() {
  [ "$WATCH" -eq 1 ] || return 0
  python3 - "$PROOF_ROOT" "$TOTAL" <<'PY' &
import errno, fcntl, os, sys, time
root, total = sys.argv[1], int(sys.argv[2])
state = {}  # idx -> dict(start, alive, done)
def now_ms():
    return time.time_ns() // 1000000
def held(path):
    """True while the candidate process itself holds its lock; probed without keeping it."""
    try:
        fd = os.open(path, os.O_RDWR)
    except OSError:
        return False
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        if error.errno in (errno.EAGAIN, errno.EACCES):
            return True
        return False
    else:
        fcntl.lockf(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)
def finish(idx, st):
    st['done'] = True
    if st.get('start') is not None and st.get('alive') is not None and st['alive'] >= st['start']:
        out = os.path.join(root, 'w%d' % idx, 'out')
        for name, value in (('start_ms', st['start']), ('end_ms', st['alive'])):
            tmp = os.path.join(out, name + '.tmp')
            with open(tmp, 'w') as fh:
                fh.write('%d\n' % value)
            os.replace(tmp, os.path.join(out, name))
stop = os.path.join(root, 'watch.stop')
parent = os.getppid()
while True:
    if os.getppid() != parent or not os.path.isdir(root):
        break  # the proof is gone (ended, killed or cleaned up): nothing is left to record
    stopping = os.path.exists(stop)
    for idx in range(1, total + 1):
        st = state.setdefault(idx, {})
        if st.get('done'):
            continue
        out = os.path.join(root, 'w%d' % idx, 'out')
        sampled = now_ms()  # the clock first, then the proof: the start mark exists and the candidate process holds its lock
        if not os.path.exists(os.path.join(out, 'started')):
            if os.path.exists(os.path.join(out, 'exit')) or stopping:
                finish(idx, st)
            continue
        if held(os.path.join(out, 'alive.lock')):
            # Every recorded time is one at which the candidate process was seen running its script, so the first and
            # the last of them bound a stretch inside its own run; a single sample is one such instant.
            if st.get('start') is None:
                st['start'] = sampled
            st['alive'] = sampled
            if stopping:
                finish(idx, st)
        else:
            finish(idx, st)
    if all(state.get(i, {}).get('done') for i in range(1, total + 1)):
        break
    time.sleep(0.001)
PY
  WATCHER_PID=$!
}

stop_watcher() {
  [ -n "$WATCHER_PID" ] || return 0
  : >"$PROOF_ROOT/watch.stop"
  wait "$WATCHER_PID" 2>/dev/null || true
  WATCHER_PID=
}

start_watcher

idx=0
for script in "${CANDIDATES[@]}"; do
  idx=$((idx + 1))
  work="$PROOF_ROOT/w$idx"
  # Create then chmod: mkdir -m can still be umask-adjusted on some platforms.
  mkdir -p "$work/tmp" "$work/out"
  chmod 0700 "$work" "$work/tmp" "$work/out" \
    || die "could not chmod 0700 worker roots under $work"
  mode=$(dir_mode "$work")
  case "$mode" in
    700|0700) ;;
    *) die "failed to create mode-0700 worker root at $work (mode=$mode)" ;;
  esac
  mode=$(dir_mode "$work/tmp")
  case "$mode" in
    700|0700) ;;
    *) die "failed to create mode-0700 TMPDIR at $work/tmp (mode=$mode)" ;;
  esac

  printf 'FM_ISOLATION_CANDIDATE_BEGIN %s %s worker=%s\n' \
    "$(now_iso)" "$script" "$idx"

  (
    set +e
    export TMPDIR="$work/tmp"
    export TMP="$work/tmp"
    # Clear ambient fleet overrides so candidates cannot share a live home.
    unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
      FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND 2>/dev/null || true
    # Each worker inherits the proof's own marker divided among the workers (0 stays 0 for degraded
    # work, and a proof that holds no pass and was given none leaves its candidates with none).
    if [ "$LEASE_CANDIDATES" -eq 1 ]; then
      :  # the lease below hands the candidate its share and its own tokens
    elif [ -n "$CANDIDATE_MARKER" ]; then
      export FM_CPU_PASS_HELD=$CANDIDATE_MARKER
    else
      unset FM_CPU_PASS_HELD
    fi
    cd "$ROOT" || exit 1
    begin_ms=$(now_ms)
    # The candidate runs inside a small shell that hands it the liveness descriptor and the start mark, so its
    # interval lies inside its own run (and inside the lease). The lease's notices go to their own file on
    # --log-fd, never into the candidate's output, so a wait notice cannot hide a skip: line.
    if [ "$LEASE_CANDIDATES" -eq 1 ]; then
      "$ROOT/bin/fm-cpu-pass.sh" run --log-fd 3 --passes "$CANDIDATE_MARKER" --label "fm-test-isolation-proof $POOL candidate $idx" -- \
        bash -c "$STAMP_SHELL" _ "$script" "$work/out" "$STAMP_ENV" "$WATCH" "$STAMP_LOCK" >"$work/out/output" 2>&1 3>"$work/out/lease"
    else
      bash -c "$STAMP_SHELL" _ "$script" "$work/out" "$STAMP_ENV" "$WATCH" "$STAMP_LOCK" >"$work/out/output" 2>&1
    fi
    rc=$?
    end_ms=$(now_ms)
    duration=$((end_ms - begin_ms))
    if [ "$duration" -lt 0 ]; then
      duration=0
    fi
    printf '%s\n' "$rc" >"$work/out/exit"
    printf '%s\n' "$duration" >"$work/out/duration_ms"
    exit 0
  ) &
  WORKER_PIDS[idx]=$!
  WORKER_IDX[idx]=$idx
  ACTIVE_WORKERS=$((ACTIVE_WORKERS + 1))

  # Bound concurrency.
  while [ "$ACTIVE_WORKERS" -ge "$JOBS" ]; do
    wait_one_completed_slot
  done
done

while [ "$ACTIVE_WORKERS" -gt 0 ]; do
  wait_one_completed_slot
done

GIT_AFTER=$(global_git_snapshot)
if [ "$GIT_BEFORE" != "$GIT_AFTER" ]; then
  log "isolation failure: git config --global changed during the concurrent proof"
  log "--- before ---"
  printf '%s\n' "$GIT_BEFORE" >&2
  log "--- after ---"
  printf '%s\n' "$GIT_AFTER" >&2
  AGG_RC=1
  FAILED=$((FAILED + 1))
fi

# Cross-process artifact check: no candidate may leave debris outside the
# proof-owned TMPDIR tree. Workers only receive TMPDIR under PROOF_ROOT, so any
# residual path under PROOF_ROOT is expected and cleaned by trap. Refuse if a
# worker wrote a fixed global path we know about from audit (none remain after
# the arm-pretool stderr path uses TMPDIR).
if find "$PROOF_ROOT" -type f -name 'fm-arm-pretool-check-claude-stderr.*' 2>/dev/null | grep -q .; then
  : # allowed only under proof roots; nothing to do
fi

stop_watcher

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

# The peak the candidates actually reached: the most of their own observed run stretches [start, end] that contain
# one candidate's start. Both ends of a stretch are instants at which that candidate was seen running, so a closed
# containment is a moment when both ran. A candidate with no stretch adds none; a proof that ran one claims at least one.
PEAK=$(
  for idx in $(seq 1 "$TOTAL"); do
    if [ -s "$PROOF_ROOT/w$idx/out/start_ms" ] && [ -s "$PROOF_ROOT/w$idx/out/end_ms" ]; then
      printf '%s %s\n' "$(cat "$PROOF_ROOT/w$idx/out/start_ms")" "$(cat "$PROOF_ROOT/w$idx/out/end_ms")"
    fi
  done | awk '{ s[NR] = $1; e[NR] = $2 }
    END { peak = 0
      for (i = 1; i <= NR; i++) { c = 0; for (j = 1; j <= NR; j++) if (s[j] <= s[i] && s[i] <= e[j]) c++; if (c > peak) peak = c }
      print peak }'
)
case "$PEAK" in ''|*[!0-9]*) PEAK=0 ;; esac
if [ "$PEAK" -eq 0 ] && [ "$TOTAL" -gt 0 ]; then
  PEAK=1
fi
printf 'FM_ISOLATION_SUMMARY total=%s failed=%s concurrency=%s planned=%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$PEAK" "$JOBS" "$RUN_DURATION"

if [ -n "$JSON_PATH" ]; then
  mkdir -p "$(dirname "$JSON_PATH")"
  # Stable record order for the artifact.
  sort -t$'\t' -k1,1 "$RECORDS" -o "$RECORDS"
  jobs_enabled=0
  jobs_max=0
  if "$ROOT/bin/fm-test-run.sh" --list-concurrent-safe-families | grep -Fxq "$POOL"; then
    jobs_max=$("$ROOT/bin/fm-test-run.sh" --concurrent-safe-family-jobs-max "$POOL")
  fi
  if [ "$AGG_RC" -eq 0 ] && [ "$PEAK" -gt 1 ] && [ "$PEAK" = "$CANDIDATE_JOBS" ] \
    && [ "$PEAK" -le "$jobs_max" ]; then
    jobs_enabled=1
  fi
  write_json_artifact "$JSON_PATH" \
    "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" "$RUN_ID" \
    "$TOTAL" "$FAILED" "$PEAK" "$RUN_DURATION" "$RECORDS" "$POOL" "$jobs_enabled" "$JOBS" "$REQUESTED_JOBS"
  log "wrote isolation proof artifact: $JSON_PATH"
fi

exit "$AGG_RC"
