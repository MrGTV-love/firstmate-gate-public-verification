#!/usr/bin/env bash
# Shared prologue and fixtures for the published-contribution suites:
# tests/fm-contributions.test.sh and the focused tests/fm-contributions-*.test.sh
# files that source this helper. It sets up the temp root, the fixture clock and
# heads, and the home, forge, record, and watcher-check builders they share.
# shellcheck disable=SC2034 # Shared names are read by the sourcing suites.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-contributions)
NOW=2026-09-16T08:00:00Z
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

new_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects" "$home/fakebin"
  printf '# Backlog\n\n## Queued\n' > "$home/data/backlog.md"
  printf '#!/bin/sh\nexit 1\n' > "$home/fakebin/tmux"
  printf '#!/bin/sh\nexit 0\n' > "$home/fakebin/no-mistakes"
  chmod +x "$home/fakebin/"*
  printf '%s\n' "$home"
}

bearings() {
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    FM_BEARINGS_NOW="$NOW" "$ROOT/bin/fm-bearings-snapshot.sh" --json
}

record() { # home id number forge-state mergeability [hold]
  local home=$1 id=$2 number=$3 state=$4 mergeable=$5 hold=${6:-}
  mkdir -p "$home/data/$id"
  printf -- '- [ ] %s - Contribution %s https://github.com/o/r/pull/%s (repo: sample) (kind: ship) %s\n' \
    "$id" "$id" "$number" "$hold" >> "$home/data/backlog.md"
  jq -n --arg task "$id" --arg url "https://github.com/o/r/pull/$number" \
    --arg head "$HEAD_A" --arg at "$NOW" --arg state "$state" --arg mergeable "$mergeable" '
    {schema:"fm-contributions.v1",task:$task,records:[{
      url:$url,kind:"pr",checked_at:$at,error:null,pending:[],seen:[],verdict:null,
      observation:{head:$head,state:$state,draft:false,mergeable:$mergeable,
        review_decision:"APPROVED",can_merge:false,
        checks:[{name:"test",id:1,status:"completed",conclusion:"success",started_at:$at}],
        reviews:[],events:[]}}]}' > "$home/data/$id/contributions.json"
}

mutate_record() {
  jq "$3" "$1/data/$2/contributions.json" > "$1/update.json" || fail 'fixture mutation failed'
  mv "$1/update.json" "$1/data/$2/contributions.json"
}

forge_home() {
  local home=$1
  mkdir -p "$home/forge" "$home/root/bin" "$home/wt"
  printf '#!/bin/sh\nexit 0\n' > "$home/root/bin/fm-guard.sh"
  chmod +x "$home/root/bin/fm-guard.sh"
  printf 'worktree=%s/wt\nkind=ship\n' "$home" > "$home/state/delivery.meta"
  chmod 600 "$home/state/delivery.meta"
  record "$home" delivery 8 open mergeable
  printf '%s\n' "$HEAD_A" > "$home/forge/head"
  printf '[]\n' > "$home/forge/comments.json"
  printf '[]\n' > "$home/forge/reviews.json"
  printf '[]\n' > "$home/forge/inline.json"
  printf '[]\n' > "$home/forge/labels.json"
  printf '[]\n' > "$home/forge/events.json"
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
case "$*" in
  'pr view '*headRefOid,reviewDecision*)
    jq -n --arg head "$(cat "$FORGE/head")" '{headRefOid:$head,reviewDecision:"APPROVED"}' ;;
  'pr view '*headRefOid*) cat "$FORGE/head" ;;
  'pr view '*state*) printf 'OPEN\n' ;;
  'api repos/o/r/pulls/8'|'api repos/o/r/pulls/9'|'api repos/o/r/pulls/10')
    jq -n --arg head "$(cat "$FORGE/head")" --arg state "$(cat "$FORGE/state" 2>/dev/null || printf open)" '
      {state:(if $state == "open" then "open" else "closed" end),user:{login:"author"},head:{sha:$head},draft:false,
       mergeable:(if $state == "open" then true else null end),
       merged_at:(if $state == "merged" then "2026-09-16T07:00:00Z" else null end)}' ;;
  'api repos/o/r/issues/9')
    jq -n --slurpfile labels "$FORGE/labels.json" '{state:"open",user:{login:"author"},labels:$labels[0]}' ;;
  'api repos/o/r/issues/'*'/events?'*) jq -c . "$FORGE/events.json" ;;
  'api repos/o/r/issues/'*'/comments?'*) jq -c . "$FORGE/comments.json" ;;
  'api repos/o/r/pulls/'*'/reviews?'*) jq -c . "$FORGE/reviews.json" ;;
  'api repos/o/r/pulls/'*'/comments?'*) jq -c . "$FORGE/inline.json" ;;
  'api repos/o/r/commits/'*'/check-runs?'*)
    printf '{"check_runs":[{"name":"test","id":1,"status":"completed","conclusion":"success","started_at":"2026-09-16T08:00:00Z"}]}\n' ;;
  'api repos/o/r/commits/'*'/statuses?'*) printf '[]\n' ;;
  'api repos/o/r') printf '{"permissions":{"push":false}}\n' ;;
  *) printf 'unexpected gh fixture call: %s\n' "$*" >&2; exit 1 ;;
esac
SH
  chmod +x "$home/fakebin/gh"
  fm_gh_http_shim "$home/fakebin"
}

with_home() {
  local home=$1; shift
  PATH="$home/fakebin:$PATH" FORGE="$home/forge" HEAD_A="$HEAD_A" GH_SHIM_LOG="$home/forge/shim.log" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home/root" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_CONTRIBUTIONS_NOW="$NOW" "$@"
}

registered_checks() {
  local home=$1 check
  for check in "$home/state/"*.check.sh; do
    [ -f "$check" ] || continue
    with_home "$home" bash "$check" || fail 'registered check failed'
  done
}

wrap_forge() { # home: log gh calls and apply per-call faults from $FORGE/fault
  local home=$1
  mv "$home/fakebin/gh" "$home/fakebin/gh-fixture"
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
# The HTTP-faithful gh receives `api -i [-H If-None-Match: ...] <endpoint>`; the faults and the call log
# below speak the plain `api <endpoint>` form.
plain=$(printf '%s' "$*" | sed -E 's/^api -i /api /; s/ -H If-None-Match: [^ ]+//')
printf '%s\n' "$plain" >> "$FORGE/calls"
fault=$(cat "$FORGE/fault" 2>/dev/null || true)
case "$fault" in latency) sleep "${FORGE_LATENCY:-2}" ;; esac
# Concurrent forge callers each advance one shared clock. Truncating it in
# place races with the other callers and the fake date: an interleaved write
# can publish a half-written value (or the 6 an emptied read computes), and a
# caller could see torn arithmetic. Publish every new value by rename so each
# reader always sees one complete old-or-new clock.
clock_bump() {
  local tmp
  tmp=$(mktemp "$FORGE/clock.XXXXXX")
  printf '%s\n' "$(( $(cat "$FORGE/clock") + $1 ))" > "$tmp"
  mv -f "$tmp" "$FORGE/clock"
}
case "$fault:$plain" in
  # Advance once before the parallel read wave; its readers share this clock.
  quota-wave:'api repos/o/r/pulls/8'|quota-deadline:'api repos/o/r/pulls/8') clock_bump 6 ;;
  quota-wave:'api '*|quota-deadline:'api '*|quota-issue:'api '*comments\?*|quota-issue:'api '*events\?*)
    peers=6
    [ "$fault" != quota-issue ] || peers=2
    : > "$FORGE/ready.$(printf '%s' "$plain" | shasum | cut -c1-16)"
    until [ "$(find "$FORGE" -name 'ready.*' | wc -l | tr -d ' ')" -ge "$peers" ] || [ ! -d "$FORGE" ]; do
      sleep 0.01
    done
    [ -d "$FORGE" ] || exit 1
    export GH_SHIM_REMAINING=500
    if [ "$fault:$plain" = 'quota-deadline:api repos/o/r' ]; then clock_bump 100; fi
    ;;
  reserve:'api repos/o/r/issues/9') clock_bump 6 ;;
  quota-issue:'api repos/o/r/issues/9') clock_bump 6 ;;
  exhaust:'api repos/o/r/issues/8/comments?'*) clock_bump 100 ;;
  fail-late:'api repos/o/r/pulls/8/reviews?'*) clock_bump 100; printf 'HTTP 502\n' >&2; exit 1 ;;
  fail:'api repos/o/r/pulls/8/reviews?'*) printf 'HTTP 502\n' >&2; exit 1 ;;
  down:*) printf 'HTTP 502\n' >&2; exit 1 ;;
  not-found:'api repos/o/r/'*) printf 'HTTP 404\n' >&2; exit 1 ;;
  silent:*) printf '%s\n' "$$" > "$FORGE/hung-pid"; sleep 90 ;;
  silent-9:'api repos/o/r/pulls/9') printf '%s\n' "$$" > "$FORGE/hung-pid"; sleep 90 ;;
  # The second core read keeps burning CPU, so only its owner can stop it.
  spin-second:'api repos/o/r/pulls/8'|spin-second:'api repos/o/r/pulls/9')
    if [ -e "$FORGE/first-core" ]; then printf '%s\n' "$$" > "$FORGE/hung-pid"; while :; do :; done; fi
    : > "$FORGE/first-core" ;;
  progress:*)
    # The REST helper buffers gh output. Exercise real descendant CPU progress
    # as well, so this is observable work rather than an opaque sleeping read.
    for ((step=0; step<12; step++)); do  # fixed-wait: pacing - the fixture does 12 steps of CPU work to prove progress
      python3 -c 'import time; end=time.process_time()+0.2
while time.process_time() < end: pass'
      printf 'working\n' >&2
      sleep "$FORGE_PROGRESS_DELAY"
    done ;;
  head:'pr view '*) printf '{"headRefOid":"%s","reviewDecision":"APPROVED"}\n' "$(printf 'b%.0s' $(seq 40))"; exit 0 ;;
esac
exec "$(dirname "$0")/gh-fixture" "$@"
SH
  # A controllable clock proves wall-time changes do not refuse healthy reads.
  cat > "$home/fakebin/date" <<'SH'
#!/bin/sh
if [ "$*" = +%s ] && [ -f "$FORGE/clock" ]; then cat "$FORGE/clock"; else exec /bin/date "$@"; fi
SH
  chmod +x "$home/fakebin/gh" "$home/fakebin/date"
}

shim_count() { # home kind(counted|not-modified) : REST reads (api -i) the shim logged
  grep -c "^$2 api -i " "$1/forge/shim.log" 2>/dev/null || true
}

# Record the quota a response reported, in the documented gh-ratelimit.<resource>.json format.
# A read below the floor is refused, so a test cannot lower the record by reading.
set_quota() { # home remaining reset
  jq -n --argjson remaining "$2" --argjson reset "$3" --argjson now "$(date +%s)" \
    '{resource:"core",limit:5000,remaining:$remaining,reset:$reset,observed:$now}' > "$1/state/gh-ratelimit.core.json"
}
