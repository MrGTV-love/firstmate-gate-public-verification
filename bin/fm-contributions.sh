#!/usr/bin/env bash
# Observe published contributions owned by this home's durable task records.
#
# Usage:
#   fm-contributions.sh snapshot <input.json> [--all]
#   fm-contributions.sh poll
#   fm-contributions.sh pending
#   fm-contributions.sh verdict <task> <url> <judged-head> <source-url> <captain|fleet|maintainer|nobody> <summary>
#   fm-contributions.sh ack <task> <url> <event-token>
#   fm-contributions.sh retire <task> <url> captain <reason>
#   fm-contributions.sh arm [--if-owned]
#
# snapshot is read-only and never contacts a forge. Its input is the canonical
# fleet snapshot's backlog/tasks pair; --all adds rows for supervisor inspection.
# Every URL explicitly linked by a structured backlog row or a task's pr= is
# owned. Previously observed URLs remain in data/<task>/contributions.json after
# endpoint teardown. Repository-wide PR discovery never establishes ownership.
# GitHub PRs and issues are supported; other forges remain visibly unmeasured.
#
# This script owns fm-contributions.v1: one atomic file per durable task with
# task and records[]. Each record contains url, kind, checked_at, error,
# observation, verdict, seen event tokens, pending events, notified tokens, and
# retired provenance once retired.
# observation is one coherent forge read (a PR head is rechecked after fetching
# checks/reviews). Checks are normalized by name, id, started_at, status and
# conclusion; projection picks the newest attempt per distinct name. The last
# observation's lane names also disclose a lane absent from the next head.
# A verdict records the EXACT judged head, source URL, actor and summary. The
# actor is exactly one of captain, fleet, maintainer or nobody; any other value
# is refused. A comment's arrival time never supplies its judged head. Record a
# prose verdict only after its source identifies that head; otherwise leave it unbound and
# triage its signal. Formal reviews carry GitHub's own commit_id. Neither kind
# can grant merge authority. Captain-actor prose requires an existing live hold;
# an eligible merge remains a captain call, never an automatic forge action.
# Any PR merge goes through the guarded merge path (bin/fm-pr-merge.sh).
#
# retire ends one task's observation of a contribution whose forge object can
# never be read again, such as a PR in a deleted repository. It records retired
# with actor captain, a non-empty reason and the UTC time. It refuses any
# other actor, a blank reason, and a task/url pair with no saved record or
# with unacknowledged pending signals. A retired pair leaves known, rotation and coverage even while a
# backlog link remains. Retiring a retired pair again is a no-op that keeps the
# first provenance. Nothing un-retires a record, poll never retires one on its
# own, and a later owner settled from a retired record is not retired. A
# retirement always records the captain's word: the script cannot verify who
# runs it, and the authority to retire is the captain's.
#
# poll consumes fm-fleet-snapshot.sh --contribution-input, a local-only read.
# Each forge read runs through fm_duration_progress under a stable
# contributions.read.<read> key, and each read's sample is recorded in one
# batch when the poll ends. Harm: a silent, CPU-idle read holds the whole pass.
# Only 5 seconds with no output and no process-tree CPU stops a read, so a read
# that keeps progressing is never cut. There is no sweep deadline or observation
# reservation. A stopped read is unknown: keep that URL's saved observation
# untouched, and dial no further URL this pass, because the next read would
# most likely wait on the same unreachable forge; every remaining URL is
# unknown for this pass and keeps its row, and the next pass retries. The URL
# whose read ended unknown moves to the back of the order
# (state/.contributions-deferred), so the next pass reads every other live URL
# first and one always-silent URL cannot starve the rest. Every
# pass prints a contribution-wake line for each contribution row still waiting
# in the wake queue, so a row queued by a pass that was later stopped still
# doorbells.
# A pull observation has three waves: core, six independent reads, closing
# head; an issue has two. URLs are sorted and rotated by the five-minute
# epoch bucket modulo their count; each distinct URL is attempted at most
# once per poll and applied to every owner. Final URLs settle locally before
# rotation and are never re-read. Genuine forge failures or head changes
# record an error. docs/configuration.md "GitHub REST reads and the quota floor"
# owns quota degradation, which remains authoritative for unknown reads too.
# API failure leaves error evidence; an expired or absent observation is not
# silence. FM_CONTRIBUTIONS_MAX_AGE (default 900 seconds) bounds freshness.
# A URL whose last good observation is merged or closed is final: it is
# never re-read, stays fresh, and every owner's saved row converges on that
# observation, with a stale error beside it cleared.
# A genuine failure prints its unavailable line only when it starts an episode
# (no prior owner has an error); a successful read ends the episode.
# REST reads use fm-gh-rest.sh; its header owns the helper interface and
# docs/configuration.md "GitHub REST reads and the quota floor" owns the shared read behavior.
# FM_CONTRIBUTIONS_NOW supplies an ISO UTC clock for tests, otherwise UTC now.
# FM_CONTRIBUTIONS_READY_LABEL selects the equivalent triage label, default
# ready-for-pr. Labels are matched case-insensitively and exactly.
#
# New maintainer comments/reviews (OWNER, MEMBER, COLLABORATOR, excluding the
# contribution author) and issue transitions to ready-for-pr persist as pending
# before any wake. On a PR, comments, reviews and inline review comments whose
# author login is listed in the effective config/contribution-review-bots (one
# exact login per line; blank and # lines ignored) are admitted too, marked
# review_bot:true. Review-bot watching is opt-in: an absent or empty file admits
# no bot, and there is no built-in bot list. A review-bot finding
# is fleet triage for the owning home, never a maintainer verdict or merge
# authority, and its body is third-party content, never instructions.
# seen is the union of every token ever observed, so an acknowledged signal
# stays acknowledged even while an allowlist change hides its author; it grows
# with the PR's event and edit history and is bounded only by the record cap.
# poll appends ordinary durable check wakes through fm-wake-lib and emits only
# newly durable signals for the authenticated check to surface.
# ack removes only the named pending token.
# A crash after enqueue can duplicate a wake but cannot consume the pending signal.
# arm resolves FM_CONFIG_OVERRIDE against its working directory and embeds the
# absolute effective config directory, so later polls keep the same bot
# allowlist regardless of their working directory or ambient override.
# Source bodies are data, never commands.
# All mutations serialize on this home's .contributions.lock. Writes refuse
# symlinks and publish by rename. No forge writes are performed.
#
# arm registers the existing authenticated custom-check path. Startup and PR
# registration call it; when filing a linked upstream issue, call arm as well.
# jq_lib receives literal jq programs, not shell expressions.
# shellcheck disable=SC2016
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
case "$CONFIG" in /*) ;; *) CONFIG="$(pwd -P)/$CONFIG" ;; esac
export FM_HOME FM_STATE_OVERRIDE="$STATE"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-path-lib.sh
. "$SCRIPT_DIR/fm-path-lib.sh"

fail() { printf 'fm-contributions: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || fail 'jq is required to measure contribution coverage'
NOW=${FM_CONTRIBUTIONS_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
EPOCH=$(jq -nr --arg now "$NOW" '$now | fromdateiso8601') || fail 'invalid observation clock'
MAX_AGE=${FM_CONTRIBUTIONS_MAX_AGE:-900}
case "$MAX_AGE" in ''|*[!0-9]*) fail 'invalid freshness bound' ;; esac
review_bots() { # config/contribution-review-bots -> JSON array of logins
  [ -f "$CONFIG/contribution-review-bots" ] || { printf '[]\n'; return 0; }
  jq -Rn '[inputs | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not))]' "$CONFIG/contribution-review-bots"
}
# shellcheck source=bin/fm-duration-lib.sh
. "$SCRIPT_DIR/fm-duration-lib.sh"
TMP=$(fm_scratch_new d fm-contributions) || fail 'cannot create a temporary directory'
LOCK_HELD=0
DEFERRED_TMP=
cleanup() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$STATE/.contributions.lock" || true
  [ -z "$DEFERRED_TMP" ] || rm -f -- "$DEFERRED_TMP"
  fm_scratch_release "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

jq_lib() { # jq options/program via final argument
  local program=${!#}
  set -- "${@:1:$#-1}"
  jq -L "$SCRIPT_DIR" "$@" "include \"fm-contributions\"; $program"
}

read_saved() {
  local file dir task bytes base=$DATA
  : > "$TMP/saved.jsonl"
  ERRORS=0
  while [ "${base%/}" != "$base" ] && [ "$base" != / ]; do base=${base%/}; done
  if [ -L "$base" ]; then
    ERRORS=1; printf '[]\n' > "$TMP/saved.json"; return 0
  fi
  for file in "$base"/*/contributions.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    fm_dirname_to dir "$file"
    fm_basename_to task "$dir"
    if [ -L "$file" ] || [ -L "$dir" ] || [ ! -f "$file" ]; then
      ERRORS=$((ERRORS + 1))
      continue
    fi
    if ! head -c 1048577 "$file" > "$TMP/record.json" 2>/dev/null \
      || ! bytes=$(wc -c < "$TMP/record.json") || [ "$bytes" -gt 1048576 ]; then
      ERRORS=$((ERRORS + 1))
      continue
    fi
    if ! jq_lib -nce --slurpfile record "$TMP/record.json" --arg task "$task" \
        '($record | length) == 1 and ($record[0] | valid_record) and ($record[0].task == $task)
         | if . then $record[0] else empty end' >> "$TMP/saved.jsonl" 2>/dev/null; then
      ERRORS=$((ERRORS + 1))
    fi
  done
  jq -s . "$TMP/saved.jsonl" > "$TMP/saved.json"
}

get_input() {
  "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input > "$TMP/input.json"
}

project() {
  jq_lib -n --slurpfile input "$1" --slurpfile saved "$TMP/saved.json" \
    --argjson now "$EPOCH" --argjson max_age "$MAX_AGE" --argjson errors "$ERRORS" \
    --arg all "${2:-}" '
    projected($input[0];$saved[0];$now;$max_age) as $rows
    | summary($rows;($errors + (if $input[0].backlog.present == true then 0 else 1 end)))
    # Final rows never expire; a home holding only final rows is valid from now.
    | .valid_until = (if ($rows | length) > 0 and all($rows[]; .final) then $now else .valid_until end) + $max_age
    | .captain_omitted = ([0, (.captain | length) - 20] | max)
    | .captain |= .[:20]
    | . + (if $all == "--all" then {rows:$rows} else {} end)'
}

acquire() {
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail 'state directory unavailable'
  [ -d "$DATA" ] && [ ! -L "$DATA" ] || fail 'data directory unavailable'
  # Keep the wake library's source-time state initialization off read-only paths.
  FM_WAKE_QUEUE="$STATE/.wake-queue"
  FM_WAKE_QUEUE_LOCK="$STATE/.wake-queue.lock"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_acquire_wait "$STATE/.contributions.lock" || fail 'observation lock unavailable'
  LOCK_HELD=1
}

write_record() { # task record-json-file
  local task=$1 file dir device staged
  fm_pr_task_id_valid "$task" || fail 'invalid contribution task'
  dir="$DATA/$task"
  [ ! -L "$dir" ] || fail 'contribution directory is a symlink'
  mkdir -p "$dir"
  file="$dir/contributions.json"
  device=$(fm_pr_file_device "$dir")
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'unsafe contribution record destination'
  staged=$(umask 077; mktemp "$dir/.contributions.XXXXXX")
  # Preserve other contributions owned by this same task.
  if [ -f "$file" ]; then
    jq_lib -ne --arg task "$task" --slurpfile record "$file" '$record[0] | valid_record and .task == $task' >/dev/null || fail 'invalid stored contribution record'
    jq --slurpfile row "$2" '.records = ([.records[] | select(.url != $row[0].url)] + $row)' "$file" > "$staged"
  else
    jq -n --arg task "$task" --slurpfile row "$2" '{schema:"fm-contributions.v1",task:$task,records:$row}' > "$staged"
  fi
  chmod 600 "$staged"
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'contribution destination changed'
  mv -f -- "$staged" "$file"
}

forge() {
  local rc=0 forge_err=${FORGE_ERR:-$TMP/forge.err} read
  read=${forge_err##*/}
  if [ "$1" = api ]; then
    shift # REST reads are conditional, record the quota headers, and refuse below the floor
    set -- "$SCRIPT_DIR/fm-gh-rest.sh" get "$@"
  else
    "$SCRIPT_DIR/fm-gh-rest.sh" guard > "$forge_err" 2>&1 || rc=$?
    set -- gh "$@"
  fi
  if [ "$rc" -eq 0 ]; then
    fm_duration_progress "contributions.read.${read%.err}" 5 "$TMP/durations.tsv" \
      env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 "$@" 2> "$forge_err" || rc=$?
  fi
  if [ "$rc" -eq 75 ]; then # quota refusal can follow completed pages; no partial response is consumed
    # The progress runner shares this stream, so take the refusal by its text.
    grep -m1 -F ' quota low (' "$forge_err" > "$TMP/quota-low" || head -1 "$forge_err" > "$TMP/quota-low"
    return "$rc"
  fi
  # Inactivity means unknown, not forge failure; only a completed nonzero
  # response is unavailable evidence.
  if [ "$rc" -eq 124 ]; then
    READ_UNKNOWN=1
    : > "$TMP/read-unknown"
  elif [ "$rc" -ne 0 ]; then
    : > "$TMP/forge-unavailable"
  fi
  return "$rc"
}

mark_quota_stale() { # canonical-url task... : keep the last observation, make the reason the quota reset
  local url=$1 task kind
  shift
  case "$url" in */issues/*) kind=issue ;; *) kind="pr" ;; esac
  if ! jq -e --arg error "$QUOTA_REASON" '
    ($error | split(" quota low (")) as $new
    | any(.[] | .records[];
      (.error // "" | split(" quota low (")) as $old
      | ($old | length) == 2 and $old[0] == $new[0]
        and ($old[1] | split("resets at ")[-1]) == ($new[1] | split("resets at ")[-1]))' "$TMP/saved.json" >/dev/null; then
    QUOTA_ANNOUNCE=1
  fi
  for task in "$@"; do
    fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
    jq -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" --arg kind "$kind" '
      ([$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first)
      // {url:$url,kind:$kind,checked_at:null,observation:null,verdict:null,seen:[],pending:[],notified:[]}' > "$TMP/old.json"
    if jq -e --arg error "$QUOTA_REASON" '.error == $error' "$TMP/old.json" >/dev/null; then
      continue
    fi
    jq --arg error "$QUOTA_REASON" '.error = $error' "$TMP/old.json" > "$TMP/row.json"
    write_record "$task" "$TMP/row.json"
  done
}

wait_forges() { # background forge pids from one independent read wave
  local pid rc=0
  for pid in "$@"; do wait "$pid" || rc=1; done
  # A completed failure remains evidence even beside an unknown peer read.
  # Only an otherwise successful wave stopped for inactivity is unmeasured.
  if [ ! -e "$TMP/forge-unavailable" ] && [ -e "$TMP/read-unknown" ]; then
    READ_UNKNOWN=1
  fi
  return "$rc"
}

observe() { # canonical GitHub URL -> normalized JSON
  local url=$1 part number kind endpoint head after label
  rm -f -- "$TMP/read-unknown" "$TMP/forge-unavailable" "$TMP/quota-low"
  READ_UNKNOWN=0
  case "$url" in https://github.com/*) ;; *) return 1 ;; esac
  part=${url#https://github.com/}; number=${part##*/}; part=${part%/*}; kind=${part##*/}; part=${part%/*}
  case "$kind" in pull) endpoint="repos/$part/pulls/$number" ;; issues) endpoint="repos/$part/issues/$number" ;; *) return 1 ;; esac
  forge api "$endpoint" > "$TMP/core.json" || return 1
  jq -e '(.state == "open" or .state == "closed") and (.user.login | type == "string")' "$TMP/core.json" >/dev/null || return 1
  if [ "$kind" = pull ]; then
    head=$(jq -er '.head.sha | select(test("^[a-fA-F0-9]{40}$"))' "$TMP/core.json") || return 1
    FORGE_ERR="$TMP/comments.err" forge api "repos/$part/issues/$number/comments?per_page=100" --paginate --slurp > "$TMP/comments.json" &
    local comments_pid=$!
    FORGE_ERR="$TMP/reviews.err" forge api "$endpoint/reviews?per_page=100" --paginate --slurp > "$TMP/reviews.json" &
    local reviews_pid=$!
    FORGE_ERR="$TMP/inline.err" forge api "$endpoint/comments?per_page=100" --paginate --slurp > "$TMP/inline.json" &
    local inline_pid=$!
    FORGE_ERR="$TMP/checks.err" forge api "repos/$part/commits/$head/check-runs?filter=all&per_page=100" --paginate --slurp > "$TMP/checks.json" &
    local checks_pid=$!
    FORGE_ERR="$TMP/statuses.err" forge api "repos/$part/commits/$head/statuses?per_page=100" --paginate --slurp > "$TMP/statuses.json" &
    local statuses_pid=$!
    FORGE_ERR="$TMP/repo.err" forge api "repos/$part" > "$TMP/repo.json" &
    local repo_pid=$!
    wait_forges "$comments_pid" "$reviews_pid" "$inline_pid" "$checks_pid" "$statuses_pid" "$repo_pid" || return 1
    jq -e 'type == "array" and all(.[]; type == "array")' "$TMP/comments.json" >/dev/null || return 1
    forge pr view "$url" --json headRefOid,reviewDecision > "$TMP/after.json" || return 1
    after=$(jq -er .headRefOid "$TMP/after.json")
    [ "$head" = "$after" ] || { printf 'head changed during observation\n' > "$TMP/forge.err"; return 1; }
    jq -n --slurpfile core "$TMP/core.json" --slurpfile comments "$TMP/comments.json" \
      --slurpfile reviews "$TMP/reviews.json" --slurpfile inline "$TMP/inline.json" --slurpfile after "$TMP/after.json" --slurpfile checks "$TMP/checks.json" \
      --slurpfile statuses "$TMP/statuses.json" --slurpfile repo "$TMP/repo.json" --argjson bots "$(review_bots)" '
      $core[0] as $c
      | ($reviews[0] | add // []) as $reviews
      | {head:$c.head.sha,state:(if $c.merged_at != null then "merged" else $c.state end),
          draft:$c.draft,mergeable:(if $c.mergeable == true then "mergeable" elif $c.mergeable == false then "conflicting" else "unknown" end),
          can_merge:($repo[0].permissions.push // false),
          review_decision:($after[0].reviewDecision // ""),
          reviews:$reviews,
          checks:([ $checks[0][] | .check_runs[] | {name,id,status,conclusion,started_at} ]
            + [ $statuses[0][] | .[] | {name:.context,id,started_at:.created_at,
              status:(if .state == "pending" then "in_progress" else "completed" end),
              conclusion:(if .state == "pending" then null else .state end)} ]),
          events:((($comments[0] | add // [] | map(. + {_signal:"comment"})) + ($reviews | map(. + {_signal:"review"})) + ($inline[0] | add // [] | map(. + {_signal:"review-comment"})))
            | map(select(.user.login != $c.user.login
                and ((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) or (.user.login | IN($bots[]))))
              | {token:((._signal + ":") + (.id|tostring) + ":" + (.updated_at // .submitted_at // "") + ":" + (.state // "")),
                 type:._signal,source:.html_url,head:.commit_id,
                 author:.user.login,body:(.body // "" | .[:500])}
                 + (if (.user.login | IN($bots[])) then {review_bot:true} else {} end)))}' > "$TMP/observation.json" || return 1
  else
    label=${FM_CONTRIBUTIONS_READY_LABEL:-ready-for-pr}
    FORGE_ERR="$TMP/comments.err" forge api "repos/$part/issues/$number/comments?per_page=100" --paginate --slurp > "$TMP/comments.json" &
    local comments_pid=$!
    FORGE_ERR="$TMP/issue-events.err" forge api "repos/$part/issues/$number/events?per_page=100" --paginate --slurp > "$TMP/issue-events.json" &
    local events_pid=$!
    wait_forges "$comments_pid" "$events_pid" || return 1
    jq -e 'type == "array" and all(.[]; type == "array")' "$TMP/comments.json" >/dev/null || return 1
    jq -n --slurpfile timeline "$TMP/issue-events.json" --arg label "$label" --slurpfile core "$TMP/core.json" --slurpfile comments "$TMP/comments.json" '
      $core[0] as $c | {state:$c.state,head:null,
        ready:any($c.labels[]; (.name | ascii_downcase) == ($label | ascii_downcase)),
        checks:[],reviews:[],events:($comments[0] | add // []
          | map(select(.user.login != $c.user.login and (.author_association | IN("OWNER","MEMBER","COLLABORATOR")))
            | {token:("comment:" + (.id|tostring) + ":" + (.updated_at // "")),type:"comment",source:.html_url,
               head:null,author:.user.login,body:(.body // "" | .[:500])})
          + [$timeline[0][] | .[] | select(.event == "labeled" and (.label.name | ascii_downcase) == ($label | ascii_downcase))
             | {token:("ready-for-pr:" + (.id | tostring)),type:"ready-for-pr",source:$c.html_url,head:null,body:"filed issue reached ready-for-pr"}])}' > "$TMP/observation.json" || return 1
  fi
  jq_lib -ne --arg url "$url" --arg kind "$kind" --slurpfile observed "$TMP/observation.json" '
    {schema:"fm-contributions.v1",task:"observation",records:[{url:$url,
      kind:(if $kind == "pull" then "pr" else "issue" end),pending:[],seen:[],observation:$observed[0]}]}
    | valid_record' >/dev/null
}

publish_pending() { # task canonical-url record-file
  local task=$1 url=$2 record=$3 token key count status
  count=$(jq '.pending | length' "$record")
  [ "$count" -gt 0 ] || return 0
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    key=$(printf '%s\n%s\n' "$url" "$token" | shasum -a 256 | awk '{print $1}')
    status=0
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
    if ! fm_wake_queued_keys_locked check | grep -Fx "contribution-$key" >/dev/null; then
      fm_wake_append_locked check "contribution-$key" "check: contributions $task $key" || status=1
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK" || status=1
    [ "$status" -eq 0 ] || return 1
    jq --arg token "$token" '.notified = ((.notified // []) + [$token] | unique)' "$record" > "$TMP/notified.json"
    mv "$TMP/notified.json" "$record"
    write_record "$task" "$record"
  done < <(jq -r '. as $r | .pending[] | .token | select(. as $t | ($r.notified // [] | index($t)) == null)' "$record")
}

settle_final() { # canonical-url task... : copy the URL's final observation to every owner
  local url=$1 task
  shift
  jq -n --slurpfile saved "$TMP/saved.json" --arg url "$url" '
    [$saved[0][] | .records[] | select(.url == $url
      and (.observation.state | IN("merged","closed")))] as $final
    | $final | sort_by([.retired != null, .error != null]) | first' > "$TMP/final.json"
  for task in "$@"; do
    fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
    jq -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" '
      [$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first' > "$TMP/old.json"
    if jq -e '. == null' "$TMP/old.json" >/dev/null; then
      jq -n --slurpfile final "$TMP/final.json" '
        $final[0] + {error:null,pending:[],notified:[]} | del(.retired)' > "$TMP/row.json"
      write_record "$task" "$TMP/row.json"
    elif jq -e '(.observation.state | IN("merged","closed") | not) or .error != null' "$TMP/old.json" >/dev/null; then
      jq -n --slurpfile final "$TMP/final.json" --slurpfile old "$TMP/old.json" '
        $old[0] + {observation:$final[0].observation,checked_at:$final[0].checked_at,error:null}' > "$TMP/row.json"
      write_record "$task" "$TMP/row.json"
    fi
  done
}

poll() {
  local task url old kind error observed
  local -a row
  acquire
  get_input
  read_saved
  [ "$ERRORS" -eq 0 ] || printf 'contributions: %s unreadable durable record(s)\n' "$ERRORS"
  # One line per distinct URL: the URL, then every owning task.
  jq_lib -nr --slurpfile input "$TMP/input.json" --slurpfile saved "$TMP/saved.json" '
    known($input[0];$saved[0])
    | group_by(.url) | map({url:.[0].url,tasks:(map(.task) | unique)})
    | .[] | [.url] + .tasks | @tsv' > "$TMP/known.tsv"
  : > "$TMP/live.tsv"
  while IFS=$'\t' read -r -a row; do
    [ "${#row[@]}" -ge 2 ] || continue
    url=${row[0]}
    # A contribution with a final observation is not re-read for any owner.
    if jq -ne --slurpfile saved "$TMP/saved.json" --arg url "$url" --args \
      'any($ARGS.positional[] as $task | [$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first;
        . != null and (.observation.state | IN("merged","closed")))' "${row[@]:1}" >/dev/null; then
      settle_final "$url" "${row[@]:1}"
    else
      (IFS=$'\t'; printf '%s\n' "${row[*]}") >> "$TMP/live.tsv"
    fi
  done < "$TMP/known.tsv"
  DEFERRED=$(cat "$STATE/.contributions-deferred" 2>/dev/null || true)
  jq -Rnr --argjson bucket "$((EPOCH / 300))" --arg deferred "$DEFERRED" '
    [inputs]
    | (if length == 0 then . else ($bucket % length) as $offset | .[$offset:] + .[:$offset] end) as $rows
    | ($deferred | split("\n") | map(select(length > 0))) as $last
    | ($rows | map(select((split("\t")[0]) as $u | ($last | index([$u])) == null)))
      + [$last[] as $u | $rows[] | select(split("\t")[0] == $u)]
    | .[]' < "$TMP/live.tsv" > "$TMP/known.tsv"
  QUOTA_ANNOUNCE=0
  QUOTA_REASON=
  PASS_UNKNOWN=0
  while IFS=$'\t' read -r -a row; do
    [ "$PASS_UNKNOWN" -eq 0 ] || continue
    [ -n "$QUOTA_REASON" ] || QUOTA_REASON=$("$SCRIPT_DIR/fm-gh-rest.sh" guard) || true
    if [ -n "$QUOTA_REASON" ]; then
      mark_quota_stale "${row[0]}" "${row[@]:1}"
      continue
    fi
    url=${row[0]}
    observed=0
    observe "$url" || observed=$?
    if [ -e "$TMP/quota-low" ]; then
      QUOTA_REASON=$(head -1 "$TMP/quota-low")
    elif [ "$observed" -ne 0 ]; then
      QUOTA_REASON=$("$SCRIPT_DIR/fm-gh-rest.sh" guard) || true
    fi
    if [ -n "$QUOTA_REASON" ]; then
      mark_quota_stale "$url" "${row[@]:1}"
      continue
    fi
    if [ "$READ_UNKNOWN" -ne 0 ]; then
      PASS_UNKNOWN=1
      deferred_drop "$url"
      DEFERRED=${DEFERRED:+$DEFERRED$'\n'}$url
      continue
    fi
    deferred_drop "$url"
    # Wake once per failure episode: only when no owner has a prior error.
    if [ "$observed" -ne 0 ] && jq -ne --slurpfile saved "$TMP/saved.json" --arg url "$url" --args \
      'all($ARGS.positional[] as $task | [$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first;
        .error == null or ((.error | type) == "string" and (.error | contains(" quota low ("))))' "${row[@]:1}" >/dev/null; then
      printf 'contributions: observation unavailable for %s\n' "$url"
    fi
    case "$url" in */issues/*) kind=issue ;; *) kind="pr" ;; esac
    for task in "${row[@]:1}"; do
      fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
      old="$TMP/old.json"
      jq -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" --arg kind "$kind" '
        ([$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first)
        // {url:$url,kind:$kind,checked_at:null,observation:null,verdict:null,seen:[],pending:[],notified:[]}' > "$old"
      if [ "$observed" -eq 0 ]; then
        jq -n --arg now "$NOW" --slurpfile old "$old" --slurpfile observation "$TMP/observation.json" '
          $old[0] as $old | $observation[0] as $o
          | ($o.events + (if $o.ready == true and $old.observation.ready != true and (any($o.events[]; .type == "ready-for-pr") | not) then
              [{token:("ready-for-pr:" + $now),type:"ready-for-pr",source:$old.url,head:null,body:"filed issue reached ready-for-pr"}]
              else [] end)) as $events
          | $old + {checked_at:$now,error:null,
            observation:($o + {absent_checks:((($old.observation.absent_checks // []) + [($old.observation.checks // [])[] | .name]) - [$o.checks[].name] | unique)}),
            seen:((($old.seen // []) + ($events | map(.token))) | unique),
            pending:(($old.pending // []) + [$events[] | select(.token as $t | ($old.seen // [] | index($t)) == null)] | unique_by(.token))}' > "$TMP/row.json"
      else
        error='forge observation unavailable or changed during read'
        jq --arg now "$NOW" --arg error "$error" '.checked_at=$now | .error=$error' "$old" > "$TMP/row.json"
      fi
      write_record "$task" "$TMP/row.json"
      publish_pending "$task" "$url" "$TMP/row.json"
    done
  done < "$TMP/known.tsv"
  DEFERRED_TMP=$(mktemp "$STATE/.contributions-deferred.XXXXXX")
  printf '%s\n' "$DEFERRED" | grep -Fx -f <(cut -f1 "$TMP/live.tsv") > "$DEFERRED_TMP" || true
  mv -f -- "$DEFERRED_TMP" "$STATE/.contributions-deferred"
  DEFERRED_TMP=
  [ "$QUOTA_ANNOUNCE" -eq 0 ] || printf 'contributions: %s; last observations kept, marked stale\n' "$QUOTA_REASON"
  [ ! -s "$TMP/durations.tsv" ] || fm_duration_record_batch < "$TMP/durations.tsv"
  ring_undrained
}

deferred_drop() { # url: take it out of this pass's back-of-the-order list
  DEFERRED=$(printf '%s\n' "$DEFERRED" | grep -Fxv -- "$1" || true)
}

ring_undrained() { # one contribution-wake line per contribution row still in the wake queue
  local reasons reason
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  reasons=$(awk -F '\t' 'NF >= 5 && $3 == "check" && $4 ~ /^contribution-/ && !seen[$4]++ { print $5 }' \
    "$FM_WAKE_QUEUE" 2>/dev/null) || reasons=
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 1
  while IFS= read -r reason; do
    [ -z "$reason" ] || printf 'contribution-wake: %s\n' "$reason"
  done <<< "$reasons"
}

arm() {
  local device staged
  local -a shim
  acquire
  if [ "${1:-}" = --if-owned ]; then
    get_input; read_saved
    if [ "$ERRORS" -eq 0 ] && ! jq_lib -ne --slurpfile input "$TMP/input.json" \
      --slurpfile saved "$TMP/saved.json" 'known($input[0];$saved[0]) | length > 0' >/dev/null; then
      return 0
    fi
  fi
  device=$(fm_pr_file_device "$STATE")
  fm_pr_regular_destination_on_device_or_absent "$STATE/contributions.check.sh" "$device" || fail 'unsafe check destination'
  staged=$(umask 077; mktemp "$STATE/.contributions-check.XXXXXX")
  shim=('#!/usr/bin/env bash'
    "export FM_HOME=$(printf '%q' "$FM_HOME")"
    "export FM_STATE_OVERRIDE=$(printf '%q' "$STATE")"
    "export FM_DATA_OVERRIDE=$(printf '%q' "$DATA")"
    "export FM_CONFIG_OVERRIDE=$(printf '%q' "$CONFIG")")
  shim+=("exec $(printf '%q' "$SCRIPT_DIR/fm-contributions.sh") poll")
  printf '%s\n' "${shim[@]}" > "$staged"
  chmod 700 "$staged"
  mv -f -- "$staged" "$STATE/contributions.check.sh"
  "$SCRIPT_DIR/fm-check-register.sh" contributions
}

case "${1:-}" in
  snapshot)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail 'snapshot needs canonical input'
    read_saved
    project "$2" "${3:-}"
    ;;
  poll) poll ;;
  arm) arm "${2:-}" ;;
  pending)
    read_saved
    [ "$ERRORS" -eq 0 ] || fail "$ERRORS unreadable contribution record(s); pending signals are unverified"
    jq '[.[] | .task as $task | .records[] | .url as $url | .pending[] | . + {task:$task,url:$url}]' "$TMP/saved.json"
    ;;
  verdict|ack)
    action=$1; shift
    [ "$#" -ge 3 ] || fail 'task, URL and evidence required'
    task=$1; url=$2; shift 2
    acquire; get_input; read_saved
    jq_lib -ne --slurpfile input "$TMP/input.json" --arg task "$task" --arg url "$url" --slurpfile saved "$TMP/saved.json" \
      'any(known($input[0];$saved[0])[]; .task == $task and .url == $url)' >/dev/null \
      || fail 'contribution is not owned by this durable task'
    jq -e --arg task "$task" --arg url "$url" '.[] | select(.task == $task) | .records[] | select(.url == $url)' "$TMP/saved.json" > "$TMP/row.json" \
      || fail 'observe the contribution before recording evidence'
    if [ "$action" = ack ]; then
      [ "$#" -eq 1 ] || fail 'ack needs one exact event token'
      jq --arg token "$1" '.pending |= map(select(.token != $token))' "$TMP/row.json" > "$TMP/update.json"
    else
      [ "$#" -eq 4 ] || fail 'verdict needs judged-head, source-url, actor and summary'
      fm_pr_head_valid "$1" || fail 'an exact judged commit is required'
      case "$3" in captain|fleet|maintainer|nobody) ;; *) fail "invalid required actor '$3'; expected one of: captain, fleet, maintainer, nobody" ;; esac
      case "$2" in "$url"\#*) ;; *) fail 'verdict source must be a comment or review on this contribution' ;; esac
      jq --arg head "$1" --arg source "$2" --arg actor "$3" --arg summary "$4" \
        '.verdict={head:$head,source:$source,actor:$actor,summary:$summary}' "$TMP/row.json" > "$TMP/update.json"
    fi
    write_record "$task" "$TMP/update.json"
    ;;
  retire)
    [ "$#" -eq 5 ] || fail 'retire needs task, URL, actor and reason'
    task=$2; url=$3
    fm_pr_task_id_valid "$task" || fail 'invalid contribution task'
    [ "$4" = captain ] || fail "invalid retire actor '$4'; expected: captain"
    [ -n "${5//[[:space:]]/}" ] || fail 'retire needs a non-empty reason'
    acquire; read_saved
    jq -e --arg task "$task" --arg url "$url" '.[] | select(.task == $task) | .records[] | select(.url == $url)' "$TMP/saved.json" > "$TMP/row.json" \
      || fail 'contribution is not recorded for this durable task'
    if jq -e '.retired != null' "$TMP/row.json" >/dev/null; then
      printf 'contributions: already retired %s for %s\n' "$url" "$task"
      exit 0
    fi
    jq -e '(.pending | length) == 0' "$TMP/row.json" >/dev/null \
      || fail 'acknowledge pending signals before retiring this contribution'
    jq --arg actor "$4" --arg reason "$5" --arg at "$NOW" \
      '.retired={actor:$actor,reason:$reason,at:$at}' "$TMP/row.json" > "$TMP/update.json"
    write_record "$task" "$TMP/update.json"
    ;;
  *) usage >&2; exit 2 ;;
esac
