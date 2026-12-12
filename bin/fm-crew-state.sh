#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed under bin/fm-nm-run-lib.sh's contract, else
# the pane busy-signature) and reconciles the possibly-stale log against it.
# A ship `done:` is current-state done only when bin/fm-dod-lib.sh accepts the
# named head as reachable outside the worker's disposable copy; otherwise blocked.
#
# The determinism lives entirely here - run-step / pane / log reads, fixed
# mapping logic, and terminal passed-run PR detail from bounded evidence only,
# with no heuristics and no LLM.
# For a terminal passed no-mistakes run, a matching merge-poll retirement
# receipt is local merged evidence; otherwise one forge read is tried. Its bound
# comes from this host's measured forge-read durations (fm_duration_timed, key
# crew-state.forge-read, with a cold-start fallback of 5s), so a loaded host
# stretches it instead of cutting a healthy read. fm_duration_timed reads its clock
# with perl, so a host without perl runs the read under the same measured bound
# (fm_duration_limit) through fm_run_timed and records no sample.
# FM_CREW_STATE_NO_FORGE=1 keeps the receipt read but skips the forge fallback.
# An absent or unreadable PR identity yields an honest unknown, never an
# optimistic merged claim, and so does a forge read that hit its bound: the PR
# state is then reported unknown (forge read timed out; try again).
# Output is one stable, parseable, token-tight line firstmate can read every
# heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|unknown> · source: <run-step|pane|status-log|remote-endpoint|none> · <detail>
#
# fm-crew-state.sh <id> --ready-pr prints only the attributed checks-green
# run's PR URL, or nothing if that evidence is absent or superseded.
# This is a registration candidate, not a review or merge decision.
#
# An omp session that publishes a live-model record (bin/fm-omp-live-model.ts)
# adds trailing components, after any detail, to the default state line:
#   model-drift: <provider/id> live (recorded <provider/id>)
#       the model serving the session differs from the model recorded at launch,
#       for example after omp moved it down a fallback chain. A record is
#       compared only when the launch recorded an explicit provider/id.
#   run-error: <message>
#       the session's last run ended in an error that no retry or fallback
#       recovered, so a session that stopped on an error says so.
#   model-stale: <model> on <harness> is older than <newer> in the <harness> catalog
#       any harness: the launch was told, at spawn, that a newer model of the
#       same family was in its catalog (bin/fm-model-freshness.sh owns the rule).
#       A trailing "(admitted by captain pin)" or "(admitted at launch)" marks a
#       stale model the spawn gate let through (docs/configuration.md#model-freshness).
# Absence of either component is not evidence of health: a session that has not
# published a record (not omp, not yet started, or remote) adds nothing.
# Each run-attribution lookup uses FM_CREW_STATE_NM_TIMEOUT as a no-output/no-CPU
# interval (default 900 seconds), not a wall-clock deadline. Slow productive reads
# finish and are used. A proven stalled lookup is never retried and ends the line
# with `run-store: skipped (no output or CPU progress)`. A cut first status read leaves the pane and
# status-log fallback below to answer. A cut overview, inventory, id-addressed
# status or identity runs-list read reports an unknown run-step verdict. A cut
# runs-list read after a bound run is skipped and the bare status answer stands;
# a cut fallback runs-list leaves the pane and status-log fallback to answer.
# After the first cut, no later no-mistakes read runs in that crew read: each
# counts as cut without running (FM_NM_READ_STALLED in bin/fm-nm-run-lib.sh), so
# a wedged daemon costs one interval and the fallbacks above still answer.
#
# A run-step reading whose run came from inventory selection ends its detail
# with a `run: <id>` field naming that run, and a terminal one appends
# `pr=<url>` after it. The field is always the last clause of the detail so the
# separator never splits a sentence. The supersession verdict labels the same id
# `earlier run: <id>`, and a verdict taken from the ledger's own row carries no
# run id at all, because there the id belongs to a run the verdict did not come
# from (rule 2b).
#
# Logic, numbered for reference; rules 2b and 3 each record that rule 3's
# status-log reconciliation is applied before rule 2b:
#   1. Resolve worktree + backend target + kind from state/<id>.meta. A meta
#      recording remote_host= is a remote secondmate: its worktree and endpoint
#      live on that host, so the local worktree and pane reads are skipped and
#      the remote host is asked for the endpoint's recovery-grade state
#      (fm-on.sh + fm-remote-secondmate-control.sh state). alive falls through
#      to the routed status log; dead/missing report the remote verdict; an
#      unreachable or unreadable remote reports unknown-remote, never a false
#      gone/dead.
#   2. Matching no-mistakes run for this crew's branch AND current code identity,
#      active or terminal (from `axi status`, or the coarse `no-mistakes runs`
#      fallback)? Branch name alone is not enough: a historical run on a reused
#      branch whose head was rewritten or diverged must not be attributed.
#      A run EXECUTING on this crew's branch (pending, running, fixing or ci -
#      the detail-object vocabulary, which carries all four; the selected route
#      re-reads it by id and the legacy route passes the same detail SHAPE, and
#      neither is the overview table's narrower status column)
#      is authoritative REGARDLESS of head (fm_nm_run_is_executing in
#      bin/fm-nm-run-lib.sh) as long as an explicit probe has not ANSWERED that
#      the daemon is down (nm_daemon_answered_down): the rebase step
#      integrates newer main into the branch, by merge where
#      `rebase: strategy: merge` is set and otherwise by rewriting the submitted
#      commits, CI merge-conflict repair can still rewrite its history, and fix
#      rounds commit in the pipeline's own checkout, so a
#      live run's head routinely differs from the local head, and reading an
#      older run that still matches the local head would report a working crew
#      as failed - but
#      a record still saying `running` because the daemon died under it is
#      evidence from a dead instrument, exactly as for a terminal record, and
#      must not answer once the worktree has moved off the run head. Every
#      other run -
#      terminal, or parked at a gate - matches only when its head equals the
#      worktree HEAD, or the worktree HEAD is an ancestor of the run head
#      (pipeline fix commits advanced the run on the same line of history);
#      local work that advanced past the run head, or diverged from it,
#      invalidates attribution. While the pipeline owns the branch
#      (branch_sync.state=pipeline_owned), its own custody attribution also
#      binds ANY ACTIVE run - executing or parked - without head equality
#      (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh), and that
#      route is deliberately OUTSIDE the daemon rule below: while the pipeline
#      holds custody its own attribution is the attribution, and second-guessing
#      it here is a change to a route this fix does not otherwise touch.
#      A parked run head whose commit object the task copy never fetched cannot
#      be verified locally; that row is recognized only as a provable
#      pipeline-owned continuation - the branch's ACTIVE newest ledger row,
#      anchored by the row immediately before it having ended at exactly this
#      worktree's head (rule owned by fm_nm_runs_status_for_worktree in
#      bin/fm-nm-run-lib.sh). The coarse runs-ledger fallback has NO
#      branch-name-only acceptance: an executing `axi status` record is the one
#      live bind, so a ledger row that cannot be tied to this worktree's head
#      never answers on branch name alone. A record whose daemon has ANSWERED
#      down reads unknown and names the dead instrument on exactly ONE route:
#      the id-addressed selected run whose head this copy cannot resolve and
#      whose continuation the ledger anchor proves. The coarse ledger fallback
#      carries NO such verdict - it reports the same status word for a
#      head-matching row and an anchored one, so any rule there would also catch
#      head-tied rows, and a record whose head still equals or precedes the
#      worktree HEAD keeps its original working reading, as it always has.
#      A record whose
#      identity is proven by NEITHER head nor ledger anchor is not this
#      worktree's run to report on: it leaves HAVE_RUN=0 so the pane and status
#      log answer, because a stale record naming this branch must never override
#      a crew that is visibly working.
#      A run PARKED at a gate is exempt from the dead-instrument verdict: an
#      open decision stays open when the instrument dies, so it keeps its gate
#      and findings.
#      fm_nm_select_run in bin/fm-nm-run-lib.sh owns complete run selection
#      and ambiguity reporting. The selected run's id-addressed status must
#      agree on id, branch, and live/terminal class before attribution;
#      disagreement reports unknown with available candidate ids.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working
#      (the id-addressed detail read carries step words the overview does not),
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed/passed-with-override/passed-with-skips -> done,
#      failed -> failed, cancelled -> unknown (no verdict unless the green
#      delivery safeguard below applies). A cancelled outcome takes precedence
#      over an interrupted step's failed status or outstanding gate findings;
#      it does not rewrite historical events or backlog records.
#      passed-with-override is a passing outcome
#      carrying an explicitly approved Test or CI exception (no-mistakes' own
#      vocabulary), read identically to a clean passed. passed-with-skips is
#      also a passing outcome (publication or CI verification was
#      automatically skipped, no-mistakes' own vocabulary), read as done but
#      with that skip kept visible in the detail, unlike a clean passed.
#      EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a check of the full ci-step log overrides working -> done once checks read
#      green, so a green PR is never silently read as still-validating. And a
#      terminal failed or cancelled run whose only unfinished step is the ci
#      monitor, after every substantive step completed (an explicitly skipped
#      rebase is allowed) and the ci log's last marker reads checks green,
#      also reads done only when the bounded forge read confirms the PR is
#      open (held-for-merge) or merged. Closed, missing, unreadable, or skipped
#      forge evidence leaves the original failed or unknown classification.
#      A monitor whose only remaining job is to observe a merge decision must not
#      convert the absence of that decision into a failure verdict
#      (nm_reclassify_failed_run_as_held_green). A run whose daemon marked it
#      ci_monitor_interrupted (outcome ci-monitor-interrupted; the shared daemon
#      restarted under the merge poll) reads done only when its steps[] table
#      has every step completed (only the interrupted ci monitor may be
#      recorded skipped), the pr step completed, the run records a PR, and the
#      bounded forge read confirms that PR is open or merged; the detail names
#      the observed disposition and the PR (nm_interrupted_run_is_finished). It
#      takes precedence over the worker's own declarations like every
#      attributed run. Any other step state, no recorded PR, or a closed,
#      missing, unreadable, or skipped forge read reads unknown on every route:
#      the id-addressed route (unrecognized run status), the outcome arm
#      (outcome: ci-monitor-interrupted), and the status-only arm (status:
#      ci_monitor_interrupted). The first two keep the reading they had before
#      the status was mapped; the status-only arm read working then and now
#      agrees with them, because the run is terminal and a terminal run is
#      never working. In the
#      coarse runs-ledger fallback (no steps table, no ci log), a terminal
#      FAILED record whose daemon an explicit probe proves down reads unknown,
#      never failed: an instrument failure must not read as work failure
#      (nm_daemon_probe_down).
#   2b. A TERMINAL reading - failed OR done - is authoritative only
#      while nothing newer contradicts it, because head identity binds whatever
#      run last sat on this head, not necessarily this branch's current one -
#      and a stale terminal reading here is promoted into a captain-facing
#      terminal outcome by bin/fm-inactive-reconcile.sh. A false SUCCESS is the
#      worse of the two mistakes, because nobody goes looking, so the currency
#      test is the same in both directions: a later run on this branch that
#      cannot be bound here is reported as unknown - history, but no proof of
#      the present. A FAILED reading is additionally answered from a newer
#      record where one states a terminal outcome for this worktree: a later
#      COMPLETED run the ledger proves is current, or the ledger's own FAILED
#      verdict; a later CANCELLED row carries no verdict, so it leaves the
#      failure unprovable (unknown) like any other unbindable row. A DONE
#      reading claims no such verdict, because unknown is already the whole
#      answer a contradicted success may publish.
#      Because the ledger has no run ID,
#      an equal head does not identify a rerun; a terminal row supplies newer
#      truth when its observable status, head, or PR differs. Nothing else does,
#      so a real failure is never hidden. The whole rule needs two records to
#      compare, so it applies only to a run attributed from `axi status`: a
#      coarse reading IS the ledger's own answer for this worktree, and a record
#      cannot supersede itself.
#      A self-declared pause or done in the status log is NOT one of those
#      records. The reader once ordered such a declaration against the ledger's
#      date column, let a later one supersede the failure, and published the
#      ordering it believed it had proven as a detail field. Those rules were
#      removed after repeated defects: the date column stamps a run's START, so
#      it can never prove a declaration newer than the moment the run finished,
#      and every narrowing of the rule left another shape in which a real
#      failure was hidden or a crew's mid-run word was minted as a terminal
#      verdict. The reader now claims no ordering between the log and the run:
#      where a later ledger row leaves the current state unprovable it answers
#      unknown, and otherwise the failed reading stands.
#      Independently of outcome, a terminal reading publishes a PR only when the
#      current-run evidence still attributes that reading, or when the ledger
#      offers no row for this branch at all: an absent row is absence of
#      contradicting evidence, not disproof, and one record cannot be
#      authoritative for the verdict while being untrusted for the link that
#      makes it actionable (the long-inactive crews bin/fm-inactive-reconcile.sh
#      scans routinely have runs outside the listing window). A row that EXISTS
#      and cannot be bound still publishes no PR.
#      Every answer here is reached only AFTER rule 3 below has reconciled the
#      status log, so rule 3's daemon-socket-down override outranks all of them,
#      not merely a plainly attributed run record: an instrument failure must not
#      read as work failure. A verdict taken from the ledger row also names that
#      row's status and PR together and names the attributed run only as the
#      reading that row could not be bound to, so a single line never labels one
#      run's outcome with another run's identity, and never asserts a second,
#      earlier run the unbindable row does not prove.
#      With the read cache on (bin/fm-nm-read-cache-lib.sh), its database check
#      proving the attributed run is still the branch's newest terminal run
#      stands in for the ledger read, because that is the newest row's whole
#      answer; a disabled cache or an unreadable database reads the ledger.
#   3. Reconcile the status log through fm-classify-lib.sh's status_current_line:
#      open decisions survive unrelated events and continuation prose cannot
#      hide a declaration. Ship/scout terminal declarations supersede stale log
#      decisions. If it says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked. A `blocked:` line that reports a
#      refused or missing daemon socket remains blocked even if an attributed
#      run record is stale or terminal, for as long as that blocker is still the
#      log's latest event; this reconciliation runs BEFORE rule 2b, so that
#      blocker also outranks rule 2b's supersession and unknown answers. The
#      same holds for any open decision when the run
#      record itself is UNVERIFIED (its daemon answered down): the crew saw its
#      gate or blocker first hand, so needs-decision stays parked and blocked
#      stays blocked, with the unverified record named as the reason.
#      Other daemon, timeout, or unreachability
#      claims are superseded BECAUSE THE RUN IS ALIVE when the run is
#      running/fixing with recent reported activity: a killed or timed-out drive
#      call is not daemon death, so that claim is answered by steering the crew
#      to reattach, not by escalating.
#   4. No current run for this crew (pre-validation, uninitialized repository,
#      proven historical head, or kind=scout): fall back to the recorded
#      backend's pane busy state, then the resolved status declaration
#      when its verb maps to a recognized run-state. Decision-only events such as
#      `resolved` never become current state or detail.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux and herdr, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Read-only for the task, its worktree and the pipeline. Its one write is the
# disposable per-task read cache under state/, which keeps the no-mistakes reads
# of a finished run from being made again; every other read is made fresh (the
# contract is owned by bin/fm-nm-read-cache-lib.sh; FM_CREW_STATE_NM_CACHE=off
# reads everything fresh). Always exits 0 on a successful read regardless
# of state; exit 2 only on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-duration-lib.sh
. "$SCRIPT_DIR/fm-duration-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

ID=${1:-}
OUTPUT=${2:-}
if [ -z "$ID" ] || [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$OUTPUT" != --ready-pr ]; }; then
  echo "usage: fm-crew-state.sh <id> [--ready-pr]" >&2
  exit 2
fi

# Fleet snapshot composition supplies its captured metadata path here so every
# state read resolves the same task generation selected by that snapshot.
META=${FM_CREW_STATE_META_OVERRIDE:-"$STATE/$ID.meta"}
LOG=${FM_CREW_STATE_STATUS_OVERRIDE:-"$STATE/$ID.status"}
SEP=' · '

# Trailing components from the session's live-model record (header owns them);
# set once the task's metadata is resolved below.
LIVE_NOTE=''

# Render the requested view of the resolved state. Detail and ready PR are optional.
emit() {  # <state> <source> [detail] [ready-pr]
  if [ "$OUTPUT" = --ready-pr ]; then
    if [ "$1" = "done" ] && [ -n "${4:-}" ]; then
      printf '%s\n' "$4"
    fi
    exit 0
  fi
  local line="state: $1${SEP}source: $2"
  [ -n "${3:-}" ] && line="$line${SEP}$3"
  [ -z "$LIVE_NOTE" ] || line="$line$LIVE_NOTE"
  printf '%s\n' "$line"
  exit 0
}

# --- meta resolution --------------------------------------------------------

[ -f "$META" ] || emit unknown none "no metadata for $ID"

# The LAST value recorded for a key in a key=value file, read with no process
# started. Absent or unreadable files yield an empty value.
record_value_to() {  # <output-variable> <file> <key>
  local _line _value=''
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      "$3="*) _value=${_line#*=} ;;
    esac
  done < "$2" 2>/dev/null || :
  printf -v "$1" '%s' "$_value"
}

meta_value_to() {  # <output-variable> <key>
  record_value_to "$1" "$META" "$2"
}

WT='' KIND='' HARNESS='' REMOTE_HOST='' META_MODE='' META_PROJECT=''
meta_value_to WT worktree
meta_value_to KIND kind
meta_value_to HARNESS harness
meta_value_to REMOTE_HOST remote_host
[ -n "$KIND" ] || KIND=ship

# Live-model components for a local omp task. A secondmate publishes into its
# own home's state; every other kind publishes into this home's state.
if [ "$HARNESS" = omp ] && [ -z "$REMOTE_HOST" ]; then
  _live_file="$STATE/$ID.live-model"
  if [ "$KIND" = secondmate ]; then
    meta_value_to _live_home home
    _live_file=${_live_home:+$_live_home/state/.omp-live-model}
  fi
  if [ -n "$_live_file" ] && [ -r "$_live_file" ]; then
    record_value_to _live_model "$_live_file" model
    record_value_to _live_error "$_live_file" error
    # Record text never carries the component separator into the line.
    _live_model=${_live_model//·/}
    _live_error=${_live_error//·/}
    meta_value_to _recorded_model model
    # The launch records a model with an optional thinking suffix; the record
    # holds the bare provider/id. A bare fuzzy pattern cannot be compared.
    case "$_recorded_model" in
      *:off|*:minimal|*:low|*:medium|*:high|*:xhigh|*:max|*:auto) _recorded_model=${_recorded_model%:*} ;;
    esac
    case "$_recorded_model" in
      */*) [ -z "$_live_model" ] || [ "$_live_model" = "$_recorded_model" ] \
        || LIVE_NOTE="${SEP}model-drift: $_live_model live (recorded $_recorded_model)" ;;
    esac
    [ -z "$_live_error" ] || LIVE_NOTE="$LIVE_NOTE${SEP}run-error: $_live_error"
  fi
fi

# The spawn-time freshness warning (bin/fm-model-freshness.sh) stays on the task
# record, so a worker launched on a model a newer catalog model has passed keeps
# saying so on every line.
meta_value_to _model_stale model_stale
_model_stale=${_model_stale//·/}
[ -z "$_model_stale" ] || LIVE_NOTE="$LIVE_NOTE${SEP}model-stale: $_model_stale"

# A torn-down (or never-created) worktree has no current state to read. A
# remote secondmate's recorded worktree is a path on ITS host, so the local
# probe proves nothing for it - the remote arm below reads the true source.
if [ -z "$REMOTE_HOST" ] && { [ -z "$WT" ] || [ ! -d "$WT" ]; }; then
  emit unknown none "worktree gone (torn down?)"
fi

# --- status log ------------------------------------------------------------

# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
# A ship `done:` is not current-state done while bin/fm-dod-lib.sh refuses the
# named-head reachability gate: that claim is blocked so a disposable copy is
# not treated as finished-and-safe.
# This read never refreshes remote-tracking refs: a fetch bounded at 30 seconds
# per remote does not fit a caller's per-task bound (bin/fm-fleet-snapshot.sh
# defaults to 10 seconds) and would repeat on every read. bin/fm-pr-check.sh,
# which runs whenever a ready report is registered (including the retries of
# bin/fm-pr-ready-reconcile.sh), refreshes the same copy before it refuses, so
# a read after it sees the fetched head.
emit_ship_status_done() {  # [extra-detail]
  local extra=${1:-} reason rc=0
  meta_value_to META_MODE mode
  meta_value_to META_PROJECT project
  reason=$(fm_dod_accept_ship_done "$KIND" "$META_MODE" "$WT" "$META_PROJECT" "$LOG_LINE" "$STATE" "$ID" "$META") || rc=$?
  if [ "$rc" -eq 0 ]; then
    emit "done" status-log "$(status_line_note "$LOG_LINE")${extra:+${SEP}$extra}"
  fi
  # A run that did not answer is unknown, not a refusal: a finished ship must not
  # read as blocked because its daemon was slow to reply.
  if [ "$rc" -eq 2 ]; then
    emit unknown status-log "$reason"
  fi
  emit blocked status-log "$reason"
}

map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    spec-conflict)  echo spec-conflict ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

LOG_RC=0
LOG_LINE=$(status_current_line "$LOG" "$KIND") || LOG_RC=$?
# A log the status read limits refuse (bin/fm-status-cap-lib.sh) is unreadable, which is
# not the same as empty: say so, naming the log, instead of answering from the pane alone.
[ "$LOG_RC" -ne 2 ] || emit unknown status-log "status log ${LOG##*/} is past the status read limits and cannot be read"
LOG_VERB=$(status_line_verb "$LOG_LINE")

# --- remote secondmate: the true source is the remote endpoint ---------------
# A remote mate's recorded worktree and backend target live on its own host, so
# the local worktree probe above and the local pane reads below would misreport
# a healthy remote mate as gone or dead. Ask the remote host for the endpoint's
# recovery-grade state over the same fm-on.sh transport fm-send uses, then read
# current activity from the routed status log exactly as for a local
# secondmate (an idle endpoint is healthy for a secondmate either way). An
# unreachable host or unreadable endpoint is reported as unknown-remote -
# explicitly NOT proof of death - so a transport blip never reads as a torn
# down or dead mate; only the remote host's own dead/missing verdict may say
# the endpoint is actually gone.
if [ -n "$REMOTE_HOST" ]; then
  if ! REMOTE_STATE=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-on.sh" "$ID" \
    fm-remote-secondmate-control.sh state "$ID" < /dev/null 2>/dev/null); then
    REMOTE_STATE=
  fi
  REMOTE_STATE=$(printf '%s\n' "$REMOTE_STATE" | tail -1)
  case "$REMOTE_STATE" in
    alive)
      if [ -n "$LOG_VERB" ]; then
        LOG_STATE=$(map_log_state "$LOG_LINE")
        if [ "$LOG_STATE" != unknown ]; then
          emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}remote endpoint alive on $REMOTE_HOST"
        fi
      fi
      emit unknown remote-endpoint "alive on $REMOTE_HOST (an idle secondmate is healthy)"
      ;;
    dead|missing)
      emit unknown remote-endpoint "remote endpoint $REMOTE_STATE on $REMOTE_HOST"
      ;;
    '')
      emit unknown remote-endpoint "unknown-remote: $REMOTE_HOST unreachable or endpoint unreadable (not proof of death)"
      ;;
    *)
      emit unknown remote-endpoint "unknown-remote: endpoint state '$REMOTE_STATE' on $REMOTE_HOST (not proof of death)"
      ;;
  esac
fi

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture instead of a bare tmux probe.
TASK_BACKEND=$(fm_backend_of_meta "$META")
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"
pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) fm_backend_target_exists tmux "$1" "$EXPECTED_LABEL" ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; a herdr crew's native `busy` is accepted
# when no record exists, but its native `idle` is NOT, because agent.get
# reports generation state (idle while a crew blocks on its own long-running
# foreground tool call) rather than turn state. The tail is captured
# unconditionally (not just for Grok) so this authoritative read also sees
# fm_busy_lib's launch-prompt backstop: without it, a launch parked on a
# recognized interactive prompt would report `working` here while the
# watcher's own poll (which always captures a tail) already classifies it
# unknown - the exact split issue #1792 describes for a different cause.
crew_busy_verdict() {  # <target>
  local tail40
  tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40=''
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40"
}

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# both classifier-backed backends (tmux and herdr) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
if ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. Both backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found; tmux's successful window inventory
  #             omitted the exact recorded window, or tmux gave one of its
  #             definitive no-session/no-server/no-socket responses (which
  #             fm_backend_tmux_agent_state owns as death, since fm-bootstrap
  #             and fm-session-start depend on it to license a respawn after a
  #             genuine server death - a socket-connection failure is NOT
  #             covered by the unknown-never-death rule above).
  #   dead    - the endpoint exists but confidently has no agent (herdr proved
  #             a shell-only pane whether its registration is absent or lingers
  #             - issue #4115;
  #             tmux's readable foreground process group is nothing but
  #             shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # Backends with no classifier (orca, zellij, and cmux all report unverified)
  # keep their historical capture-failure-means-gone reading.
  case "$TASK_BACKEND" in
    tmux|herdr) AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET") ;;
    *) AGENT_STATE=none ;;
  esac
  case "$TASK_BACKEND:$AGENT_STATE" in
    tmux:alive|herdr:alive)
      ;;
    tmux:missing|herdr:missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    tmux:dead|herdr:dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    tmux:*|herdr:*)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
    *)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
  esac
fi

# Secondmates idle on their own watcher (idle pane = healthy), so the busy
# state is not meaningful for them; read their state from the status log only.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ]; then
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
    idle) ;;
    *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
  esac
fi

# Fall back to the resolved status declaration, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  if [ "$LOG_VERB" = "done" ]; then
    emit_ship_status_done
  fi
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
