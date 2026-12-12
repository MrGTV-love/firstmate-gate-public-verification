#!/usr/bin/env bash
# Published-contribution behavior through Bearings and the authenticated checks.
# Shared prologue and fixtures live in tests/fm-contributions-helpers.sh.
set -u
# shellcheck source=tests/fm-contributions-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-contributions-helpers.sh"

test_actor_coverage() {
  local home out
  home=$(new_home actors)
  record "$home" own 1 open mergeable '(hold: choose scope) (hold-kind: captain)'
  record "$home" repair 2 open conflicting
  record "$home" external 3 open mergeable
  record "$home" landed 4 merged mergeable
  out=$(bearings "$home") || fail 'Bearings could not read contribution fixture'
  printf '%s' "$out" | jq -e '
    .contributions.known == 4 and .contributions.checked == 4
    and .contributions.counts == {captain:1,fleet:1,maintainer:1,nobody:1}
    and (.contributions.captain | length) == 1
    and .contributions.captain[0].url == "https://github.com/o/r/pull/1"
    and .contributions.complete == true and .contributions.proven_clear == false' >/dev/null \
    || fail "published deliveries must report actors and measured coverage: $out"
  pass 'only required-captain contributions are rows; other actors are counted'
}

test_stale_verdict() {
  local home out
  home=$(new_home stale)
  record "$home" changed 5 open mergeable
  mutate_record "$home" changed ".records[0].verdict = {head:\"$HEAD_B\",actor:\"captain\",source:\"https://github.com/o/r/pull/5#issuecomment-8\",summary:\"choose contract\"}"
  out=$(bearings "$home") || fail 'Bearings could not read stale verdict fixture'
  printf '%s' "$out" | jq -e '
    .contributions.stale_verdicts == 1 and .contributions.counts.captain == 0
    and .contributions.counts.fleet == 1' >/dev/null \
    || fail "a verdict on a replaced head must be STALE, not current captain work: $out"
  pass 'replaced-head verdict is stale and cannot create a captain requirement'
}

test_unchecked_is_not_silence() {
  local home out
  home=$(new_home unchecked)
  printf -- '- [ ] unseen - Unchecked https://github.com/o/r/pull/6 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  out=$(bearings "$home") || fail 'Bearings could not read unchecked fixture'
  printf '%s' "$out" | jq -e '
    .contributions.known == 1 and .contributions.checked == 0
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail "no observation must not become a proven empty actionable set: $out"
  pass 'unchecked ownership is disclosed and cannot prove silence'
}

test_newest_check_has_no_verdict() {
  local home out
  home=$(new_home no-verdict)
  record "$home" missing 7 open mergeable
  mutate_record "$home" missing '.records[0].observation.checks += [{name:"test",id:2,status:"completed",conclusion:null,started_at:"2026-09-16T08:00:01Z"}]'
  out=$(bearings "$home") || fail 'Bearings could not read missing verdict fixture'
  printf '%s' "$out" | jq -e '
    .contributions.missing_verdicts == 1 and .contributions.counts.fleet == 1
    and .contributions.counts.maintainer == 0' >/dev/null \
    || fail "newest distinct check must not inherit an earlier success: $out"
  pass 'newest check with no verdict is distinct from passing and pending'
}

test_incoming_signal() { # comment|review|inline
  local type=$1 home out count fixture wake_count
  case "$type" in comment) fixture=comments ;; review) fixture=reviews ;; *) fixture=inline ;; esac
  home=$(new_home "incoming-$type")
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register the owned delivery'
  registered_checks "$home" >/dev/null
  jq -n --arg head "$HEAD_A" --arg type "$type" '[{id:12,user:{login:"maintainer"},author_association:"OWNER",
    body:"Please clarify the contract",html_url:"https://github.com/o/r/pull/8#issuecomment-12",
    updated_at:"2026-09-16T08:01:00Z",submitted_at:"2026-09-16T08:01:00Z"}
    + (if $type == "comment" then {} else {commit_id:$head,state:"CHANGES_REQUESTED"} end)]' \
    > "$home/forge/$fixture.json"
  registered_checks "$home" >/dev/null
  jq -e '.records[0].pending | length == 1' "$home/data/delivery/contributions.json" >/dev/null \
    || fail "new maintainer $type must survive as a pending outward signal"
  [ -s "$home/state/.wake-queue" ] || fail "new maintainer $type must enqueue an ordinary durable wake"
  count=$(wc -l < "$home/state/.wake-queue")
  wake_count=$(awk 'END { print NR }' "$home/state/.wake-queue")
  [ "$wake_count" = 1 ] || fail "new maintainer $type must enqueue exactly one ordinary durable wake"
  registered_checks "$home" >/dev/null
  [ "$(wc -l < "$home/state/.wake-queue")" = "$count" ] || fail 're-poll duplicated an already enqueued event'
  [ "$(awk 'END { print NR }' "$home/state/.wake-queue")" = "$wake_count" ] || fail 're-poll duplicated an already enqueued event'
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" pending)
  printf '%s' "$out" | jq -e 'length == 1 and .[0].author == "maintainer"' >/dev/null \
    || fail 'supervisor cannot retrieve captured signal'
  pass "new maintainer $type wakes once and stays pending until acknowledged"
}

test_ready_issue_wake() {
  local home count
  home=$(new_home ready)
  forge_home "$home"
  printf -- '- [ ] filed - Measured defect https://github.com/o/r/issues/9 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery'
  registered_checks "$home" >/dev/null
  printf '[{"name":"ready-for-pr"}]\n' > "$home/forge/labels.json"
  registered_checks "$home" >/dev/null
  if [ ! -f "$home/data/filed/contributions.json" ] \
    || ! jq -e 'any(.records[].pending[]; .type == "ready-for-pr")' "$home/data/filed/contributions.json" >/dev/null; then
    fail 'ready-for-pr on an explicitly filed issue must become a planning wake'
  fi
  [ -s "$home/state/.wake-queue" ] || fail 'ready-for-pr signal never reached the durable wake path'
  count=$(awk 'END { print NR }' "$home/state/.wake-queue")
  [ "$count" = 1 ] || fail 'ready-for-pr signal must enqueue exactly one durable wake'
  registered_checks "$home" >/dev/null
  [ "$(awk 'END { print NR }' "$home/state/.wake-queue")" = "$count" ] || fail 're-poll duplicated an already enqueued ready-for-pr wake'
  pass 'ready-for-pr on a filed issue becomes a planning wake'
}

test_fresh_issue_requires_maintainer() {
  local home
  home=$(new_home fresh-issue)
  forge_home "$home"
  printf -- '- [ ] filed - Measured defect https://github.com/o/r/issues/9 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'could not observe filed issue'
  bearings "$home" | jq -e '.contributions.known == 2 and .contributions.checked == 2
    and .contributions.counts.maintainer == 2 and .contributions.counts.fleet == 0
    and .contributions.complete == true and .contributions.proven_clear == true' >/dev/null \
    || fail 'a fresh open issue did not remain measured maintainer triage'
  pass 'a fresh open issue remains measured maintainer triage'
}

test_comment_wake() { test_incoming_signal comment; }
test_review_wake() { test_incoming_signal review; }
test_inline_wake() { test_incoming_signal inline; }

test_missing_lane_remains_missing() {
  local home
  home=$(new_home absent-lane)
  forge_home "$home"
  mutate_record "$home" delivery '.records[0].observation.checks += [{name:"required-extra",id:2,status:"completed",conclusion:"success",started_at:"2026-09-16T07:59:00Z"}]'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'first poll failed'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'second poll failed'
  bearings "$home" | jq -e '.contributions.missing_verdicts == 1 and .contributions.counts.fleet == 1' >/dev/null \
    || fail 'repeated polling erased the absent lane from measured readiness'
  pass 'an absent check lane remains missing across repeated observations'
}

test_partial_freshness_keeps_measured_rows() {
  local home
  home=$(new_home mixed-age)
  record "$home" current 10 open mergeable '(hold: choose scope) (hold-kind: captain)'
  record "$home" expired 11 open mergeable
  mutate_record "$home" expired '.records[0].checked_at="2026-09-15T08:00:00Z"'
  bearings "$home" | jq -e '.contributions.known == 2 and .contributions.checked == 1
    and .contributions.counts.captain == 1 and (.contributions.captain | length) == 1
    and .contributions.proven_clear == false' >/dev/null \
    || fail 'one expired observation erased the independently measured captain row'
  pass 'mixed freshness retains measured captain work and discloses the gap'
}

test_malformed_record_cannot_prove_silence() {
  local home
  home=$(new_home malformed)
  record "$home" invalid 12 open mergeable
  mutate_record "$home" invalid '.records[0].observation.state="not-a-forge-state"'
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail 'malformed durable evidence was counted as checked'
  pass 'malformed durable evidence cannot prove silence'
}

test_issue_timeline_and_exact_ack() {
  local home token
  home=$(new_home issue-timeline)
  forge_home "$home"
  printf -- '- [ ] filed - Filed https://github.com/o/r/issues/9 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'initial poll failed'
  printf '[{"event":"labeled","id":88,"label":{"name":"ready-for-pr"}}]\n' > "$home/forge/events.json"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'timeline poll failed'
  token=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" pending | jq -er '.[] | select(.type=="ready-for-pr") | .token') \
    || fail 'add/remove between polls lost ready-for-pr transition'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" ack filed https://github.com/o/r/issues/9 "$token" || fail 'exact ack failed'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'post-ack poll failed'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" pending | jq -e 'length == 0' >/dev/null || fail 'acknowledged timeline event replayed'
  pass 'a transient ready-for-pr label wakes and its exact acknowledgement survives replay'
}

test_verdict_retains_judged_head() {
  local home
  home=$(new_home verdict-roundtrip)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery before judging its head'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" verdict delivery https://github.com/o/r/pull/8 "$HEAD_A" \
    https://github.com/o/r/pull/8#issuecomment-99 maintainer 'awaiting maintainer' || fail 'could not record judged head'
  printf '%s\n' "$HEAD_B" > "$home/forge/head"
  registered_checks "$home" >/dev/null
  printf 'pr=https://github.com/o/r/pull/8\npr_head=%s\n' "$HEAD_B" >> "$home/state/delivery.meta"
  mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
  bearings "$home" | jq -e '.contributions.stale_verdicts == 1 and .contributions.checked == 0' >/dev/null \
    || fail 'changed published head reused a current verdict'
  jq -e --arg head "$HEAD_A" '.records[0].verdict.head==$head' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'projection rewrote the judged head'
  pass 'recorded judgment keeps its exact head and is stale immediately on a published replacement'
}

test_verdict_actor_values_are_discoverable() {
  local home help out actor
  home=$(new_home verdict-actors)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery before judging its head'
  help=$("$ROOT/bin/fm-contributions.sh" --help) || fail 'verdict help did not print'
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" verdict delivery https://github.com/o/r/pull/8 "$HEAD_A" \
    https://github.com/o/r/pull/8#issuecomment-99 bogus 'no such actor' 2>&1) \
    && fail 'an unknown actor was accepted'
  [ "$(printf '%s\n' "$help" | sed -n '/^  fm-contributions.sh verdict /p')" = \
    '  fm-contributions.sh verdict <task> <url> <judged-head> <source-url> <captain|fleet|maintainer|nobody> <summary>' ] \
    || fail "help usage does not name exactly the accepted actors: $help"
  [ "$(printf '%s\n' "$help" | sed -n '/^actor is exactly one of /p')" = \
    'actor is exactly one of captain, fleet, maintainer or nobody; any other value' ] \
    || fail "help explanation does not name exactly the accepted actors: $help"
  [ "$out" = "fm-contributions: invalid required actor 'bogus'; expected one of: captain, fleet, maintainer, nobody" ] \
    || fail "refusal does not name exactly the accepted actors: $out"
  for actor in captain fleet maintainer nobody; do
    with_home "$home" "$ROOT/bin/fm-contributions.sh" verdict delivery https://github.com/o/r/pull/8 "$HEAD_A" \
      https://github.com/o/r/pull/8#issuecomment-99 "$actor" 'documented actor' >/dev/null \
      || fail "documented actor $actor was refused"
  done
  pass 'verdict help and refusal name exactly the actors the command accepts'
}

test_observed_replacement_refreshes_verdict() {
  local home
  home=$(new_home observed-replacement)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery before replacement'
  registered_checks "$home" >/dev/null
  printf '%s\n' "$HEAD_B" > "$home/forge/head"
  registered_checks "$home" >/dev/null
  with_home "$home" "$ROOT/bin/fm-contributions.sh" verdict delivery https://github.com/o/r/pull/8 "$HEAD_B" \
    https://github.com/o/r/pull/8#issuecomment-100 maintainer 'awaiting maintainer' \
    || fail 'could not record verdict on the observed replacement'
  bearings "$home" | jq -e '.contributions.checked == 1 and .contributions.stale_verdicts == 0
    and .contributions.counts.maintainer == 1 and .contributions.counts.fleet == 0' >/dev/null \
    || fail 'a current forge observation did not refresh a verdict on its observed head'
  pass 'a current forge observation refreshes a verdict after a replacement'
}

test_unobserved_head_leaves_verdict_unknown() {
  local home out
  home=$(new_home unobserved-head)
  record "$home" delivery 17 open mergeable
  mutate_record "$home" delivery ".records[0].error=\"forge unavailable\" | .records[0].verdict={head:\"$HEAD_B\",actor:\"maintainer\",source:\"https://github.com/o/r/pull/17#issuecomment-101\",summary:\"awaiting maintainer\"}"
  with_home "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input > "$home/input.json" \
    || fail 'could not collect contribution input without a forge read'
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" snapshot "$home/input.json" --all) \
    || fail 'could not project unavailable forge observation'
  printf '%s' "$out" | jq -e '.stale_verdicts == 0 and .checked == 0
    and .rows[0].verdict.freshness == "unverified"' >/dev/null \
    || fail 'an unavailable current head became a fresh or stale verdict'
  pass 'an unavailable current head leaves verdict freshness unknown'
}

test_away_yolo_is_fleet_work() {
  local home out
  home=$(new_home away-yolo)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register away delivery'
  printf 'yolo=on\n' >> "$home/state/delivery.meta"
  with_home "$home" "$ROOT/bin/fm-afk-contract.sh" enter --words 'merge the delivery PR when green' >/dev/null \
    || fail 'could not enter away posture'
  mutate_record "$home" delivery '.records[0].observation.can_merge=true'
  with_home "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input > "$home/input.json" \
    || fail 'could not collect contribution input for away posture'
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" snapshot "$home/input.json" --all) \
    || fail 'could not project away delivery'
  printf '%s' "$out" | jq -e '.checked == 1 and .counts.captain == 0 and .counts.fleet == 1' >/dev/null \
    || fail 'away yolo delivery requiring a merge remained captain work'
  pass 'away yolo delivery is fleet work without granting merge authority'
}

test_away_yolo_cross_home_is_fleet_work() {
  local home child
  home=$(new_home away-yolo-parent)
  child=$(new_home away-yolo-child)
  mkdir -p "$child/bin"
  printf '# Fixture\n' > "$child/AGENTS.md"
  printf 'child\n' > "$child/.fm-secondmate-home"
  forge_home "$child"
  with_home "$child" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register child away delivery'
  printf 'yolo=on\n' >> "$child/state/delivery.meta"
  with_home "$child" "$ROOT/bin/fm-afk-contract.sh" enter --words 'merge the delivery PR when green' >/dev/null \
    || fail 'could not enter child away posture'
  mutate_record "$child" delivery '.records[0].observation.can_merge=true'
  FM_SNAPSHOT_NOW="$NOW" with_home "$child" "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > "$child/state/home-summary.json" \
    || fail 'could not collect child contribution summary'
  printf -- '- child - fixture (home: %s; scope: fixture; projects: sample; added 2026-09-16)\n' "$child" > "$home/data/secondmates.md"
  bearings "$home" | jq -e '.contributions.checked == 1 and .contributions.counts.captain == 0
    and .contributions.counts.fleet == 1' >/dev/null \
    || fail 'cross-home away yolo delivery requiring a merge remained captain work'
  pass 'cross-home away yolo delivery is fleet work'
}

test_retired_and_unsupported_coverage() {
  local home
  home=$(new_home retained)
  record "$home" retained 14 open mergeable
  printf '# Backlog\n\n## Queued\n' > "$home/data/backlog.md"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 1
    and .contributions.proven_clear == true and .contributions.counts.maintainer == 1' >/dev/null \
    || fail 'endpoint retirement lost published ownership or proved nothing'
  printf -- '- [ ] unsupported - Filed https://gitlab.com/o/r/-/merge_requests/2 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  bearings "$home" | jq -e '.contributions.known == 2 and .contributions.checked == 1
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail 'unsupported forge silently disappeared from coverage'
  pass 'retired ownership persists and unsupported forge remains visibly unmeasured'
}

test_unsupported_forge_is_not_fleet_work() {
  local home
  home=$(new_home unsupported-forge)
  printf -- '- [ ] unsupported - Filed https://gitlab.com/o/r/-/merge_requests/2 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.unmeasured == 1 and .contributions.counts.fleet == 0
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail 'an unsupported forge was classified as fleet work instead of unmeasured coverage'
  pass 'unsupported forge coverage is disclosed without inventing fleet work'
}

test_held_unsupported_forge_is_not_captain_work() {
  local home
  home=$(new_home held-unsupported-forge)
  printf -- '- [ ] unsupported - Filed https://gitlab.com/o/r/-/merge_requests/2 (repo: sample) (kind: ship) (hold: choose scope) (hold-kind: captain)\n' >> "$home/data/backlog.md"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.unmeasured == 1 and .contributions.counts.captain == 0
    and .contributions.counts.fleet == 0 and (.contributions.captain | length) == 0
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail 'a held unsupported forge was classified as captain or fleet work'
  pass 'held unsupported forge coverage remains unmeasured'
}

test_shared_contribution_signal_wakes_once() {
  local home token pending wakes
  home=$(new_home shared-contribution-signal)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register shared contribution owner'
  printf -- '- [ ] duplicate - Filed https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  registered_checks "$home" >/dev/null
  jq -n --arg head "$HEAD_A" '[{id:12,user:{login:"maintainer"},author_association:"OWNER",
    body:"Please clarify the contract",html_url:"https://github.com/o/r/pull/8#issuecomment-12",
    updated_at:"2026-09-16T08:01:00Z",submitted_at:"2026-09-16T08:01:00Z"}]' > "$home/forge/comments.json"
  registered_checks "$home" >/dev/null
  wakes=$(awk -F '\t' 'NF >= 5 && $3 == "check" { count++ } END { print count + 0 }' "$home/state/.wake-queue")
  [ "$wakes" = 1 ] || fail "one shared contribution signal created $wakes durable wakes"
  pending=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" pending) || fail 'shared contribution pending view failed'
  printf '%s' "$pending" | jq -e 'length == 2 and ([.[].task] | sort) == ["delivery","duplicate"]' >/dev/null \
    || fail 'shared contribution owners did not retain their separate acknowledgements'
  token=$(printf '%s' "$pending" | jq -er '.[0].token') || fail 'shared contribution signal had no acknowledgement token'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" ack delivery https://github.com/o/r/pull/8 "$token" >/dev/null \
    || fail 'could not acknowledge the first shared contribution owner'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" ack duplicate https://github.com/o/r/pull/8 "$token" >/dev/null \
    || fail 'could not acknowledge the second shared contribution owner'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" pending | jq -e 'length == 0' >/dev/null \
    || fail 'shared contribution acknowledgements did not remain independent'
  pass 'shared contribution signal wakes once while retaining both acknowledgements'
}

test_watcher_keeps_diagnostics_separate_from_contribution_wakes() {
  local home out rc wakes diagnostic
  home=$(new_home watcher-diagnostics)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery for diagnostic watcher wake'
  registered_checks "$home" >/dev/null
  mkdir -p "$home/data/unreadable"
  printf 'incomplete JSON\n' > "$home/data/unreadable/contributions.json"
  jq -n --arg head "$HEAD_A" '[{id:12,user:{login:"maintainer"},author_association:"OWNER",
    body:"Please clarify the contract",html_url:"https://github.com/o/r/pull/8#issuecomment-12",
    updated_at:"2026-09-16T08:01:00Z",submitted_at:"2026-09-16T08:01:00Z"}]' > "$home/forge/comments.json"
  out="$home/watcher-diagnostics.out"
  rc=0
  with_home "$home" env FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 15 > "$out" 2> "$home/watcher-diagnostics.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "watcher did not surface contribution diagnostics: $(cat "$home/watcher-diagnostics.err")"
  diagnostic=$(awk -F '\t' -v key="$home/state/contributions.check.sh" '$3 == "check" && $4 == key { print $5 }' "$home/state/.wake-queue")
  [ "$diagnostic" = "check: $home/state/contributions.check.sh: contributions: 1 unreadable durable record(s)" ] \
    || fail "watcher wrapped a durable contribution wake into diagnostics: $diagnostic"
  wakes=$(awk -F '\t' 'NF >= 5 && $3 == "check" { count++ } END { print count + 0 }' "$home/state/.wake-queue")
  [ "$wakes" = 2 ] || fail "signal plus observer failure created $wakes durable wakes"
  pass 'watcher keeps observer diagnostics separate from contribution wakes'
}

test_expired_child_unsupported_forge_stays_unmeasured() {
  local home child
  home=$(new_home expired-unsupported-parent)
  child=$(new_home expired-unsupported-child)
  mkdir -p "$child/bin"
  printf '# Fixture\n' > "$child/AGENTS.md"
  printf 'child\n' > "$child/.fm-secondmate-home"
  printf -- '- [ ] unsupported - Filed https://gitlab.com/o/r/-/merge_requests/2 (repo: sample) (kind: ship)\n' >> "$child/data/backlog.md"
  FM_SNAPSHOT_NOW="$NOW" with_home "$child" "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > "$child/state/home-summary.json" \
    || fail 'could not collect child unsupported-forge coverage'
  jq '.contributions.valid_until=0' "$child/state/home-summary.json" > "$child/update.json"
  mv "$child/update.json" "$child/state/home-summary.json"
  printf -- '- child - fixture (home: %s; scope: fixture; projects: sample; added 2026-09-16)\n' "$child" > "$home/data/secondmates.md"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.unmeasured == 1 and .contributions.counts.captain == 0
    and .contributions.counts.fleet == 0 and .contributions.complete == false
    and .contributions.proven_clear == false' >/dev/null \
    || fail 'expired child unsupported-forge coverage became fleet work'
  pass 'expired child unsupported-forge coverage remains unmeasured'
}

test_watcher_surfaces_new_contribution_once() {
  local home out rc rows
  home=$(new_home watcher-contribution)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register delivery for watcher wake'
  registered_checks "$home" >/dev/null
  jq -n --arg head "$HEAD_A" '[{id:12,user:{login:"maintainer"},author_association:"OWNER",
    body:"Please clarify the contract",html_url:"https://github.com/o/r/pull/8#issuecomment-12",
    updated_at:"2026-09-16T08:01:00Z",submitted_at:"2026-09-16T08:01:00Z"}]' > "$home/forge/comments.json"
  out="$home/watcher.out"
  rc=0
  with_home "$home" env FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 5 > "$out" 2> "$home/watcher.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "watcher did not surface the new contribution signal: $(cat "$home/watcher.err")"
  grep -E '^check: contributions delivery [0-9a-f]{64}$' "$out" >/dev/null \
    || fail "watcher did not surface the durable contribution wake: $(cat "$out")"
  rows=$(awk -F '\t' 'NF >= 5 && $3 == "check" { count++ } END { print count + 0 }' "$home/state/.wake-queue")
  [ "$rows" = 1 ] || fail "one contribution signal created $rows durable check wakes"
  rc=0
  with_home "$home" env FM_WATCH_HANDLING_SUCCESSOR=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 5 > "$home/watcher-repeat.out" 2> "$home/watcher-repeat.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "an undrained contribution signal did not ring again: $(cat "$home/watcher-repeat.err")"
  rows=$(awk -F '\t' 'NF >= 5 && $3 == "check" { count++ } END { print count + 0 }' "$home/state/.wake-queue")
  [ "$rows" = 1 ] || fail "repeat contribution observation created $rows durable check wakes"
  : > "$home/state/.wake-queue"
  rc=0
  with_home "$home" env FM_WATCH_HANDLING_SUCCESSOR=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 2 > "$home/watcher-drained.out" 2> "$home/watcher-drained.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "a drained contribution signal re-rang the watcher: $(cat "$home/watcher-drained.out")"
  pass 'watcher surfaces one durable contribution signal, rings again while it is undrained, and stops once drained'
}

test_home_summary_coverage() {
  local home child
  home=$(new_home parent)
  child=$(new_home child)
  mkdir -p "$child/bin"
  printf '# Fixture\n' > "$child/AGENTS.md"
  printf 'child\n' > "$child/.fm-secondmate-home"
  record "$child" child-work 15 open mergeable
  FM_SNAPSHOT_NOW="$NOW" with_home "$child" "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > "$child/state/home-summary.json" \
    || fail 'child summary failed'
  printf -- '- child - fixture (home: %s; scope: fixture; projects: sample; added 2026-09-16)\n' "$child" > "$home/data/secondmates.md"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 1
    and .contributions.proven_clear == true' >/dev/null || fail 'measured child coverage did not reach parent'
  jq '.contributions.valid_until=0' "$child/state/home-summary.json" > "$child/update.json"
  mv "$child/update.json" "$child/state/home-summary.json"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.proven_clear == false' >/dev/null || fail 'expired child evidence proved parent silence'
  pass 'parent consumes measured child coverage and refuses expired child silence'
}

test_unreadable_pending_is_not_empty() {
  local home
  home=$(new_home unreadable-pending)
  record "$home" invalid 16 open mergeable
  printf 'incomplete JSON\n' > "$home/data/invalid/contributions.json"
  if with_home "$home" "$ROOT/bin/fm-contributions.sh" pending > "$home/pending.json" 2> "$home/pending.err"; then
    fail 'an unreadable signal record was presented as an empty inbox'
  fi
  pass 'unreadable pending signals refuse an empty-inbox claim'
}

# Each record's durable task identity is the directory the snapshot loop finds
# it in, exactly as `basename "$(dirname "$file")"` named it, however the data
# root is spelled and whatever bytes the directory name carries.
test_record_task_identity_matches_dirname_basename() {
  local home data name file want n=0 names=() tasks=() expected actual
  home=$(new_home task-identity)
  names=(plain dot.ted 'two words' -dash $'caf\xc3\xa9' $'nl\n' '*')
  for data in "$home/data" "$home/data/" "$home/data//"; do
    for name in "${names[@]}"; do
      n=$((n + 1))
      mkdir -p "$home/data/$name"
      file="$data/$name/contributions.json"
      want=$(basename "$(dirname "$file")")
      jq -n --arg task "$want" --arg url "https://github.com/o/r/pull/$n" --arg token "t$n" \
        '{schema:"fm-contributions.v1",task:$task,records:[{url:$url,kind:"pr",checked_at:null,error:null,
          pending:[{token:$token}],seen:[],verdict:null,observation:null}]}' > "$file"
      tasks+=("$want")
    done
    expected=$(printf '%s\0' "${tasks[@]}" | jq -Rs 'split("\u0000")[:-1] | sort')
    actual=$(with_home "$home" env FM_DATA_OVERRIDE="$data" "$ROOT/bin/fm-contributions.sh" pending | jq '[.[].task] | sort') \
      || fail "records under data root '$data' were refused"
    [ "$actual" = "$expected" ] || fail "data root '$data' named tasks $actual, expected $expected"
    rm -rf "${home:?}/data/"*/
    tasks=()
  done
  mkdir -p "$home/data/named"
  jq -n '{schema:"fm-contributions.v1",task:"other",records:[]}' > "$home/data/named/contributions.json"
  if with_home "$home" "$ROOT/bin/fm-contributions.sh" pending > /dev/null 2>&1; then
    fail 'a record naming another task was accepted'
  fi
  pass 'record task identity is the directory dirname/basename named'
}

# snapshot and pending are read-only: reading saved records never creates the
# state directory or anything else, even in a home that has none.
test_read_only_views_create_no_state() {
  local home before after
  home=$(new_home read-only-views)
  record "$home" delivery 8 open mergeable
  with_home "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input > "$TMP_ROOT/read-only-input.json" \
    || fail 'could not collect contribution input'
  rm -rf "${home:?}/state"
  before=$(find "$home" | sort)
  with_home "$home" "$ROOT/bin/fm-contributions.sh" snapshot "$TMP_ROOT/read-only-input.json" --all \
    | jq -e '.checked == 1' >/dev/null || fail 'snapshot did not read the saved record without a state directory'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" pending | jq -e 'length == 0' >/dev/null \
    || fail 'pending did not read the saved record without a state directory'
  after=$(find "$home" | sort)
  [ ! -e "$home/state" ] || fail 'a read-only contribution view created the state directory'
  [ "$after" = "$before" ] || fail "a read-only contribution view created files: $(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
  pass 'snapshot and pending create nothing in a home without state'
}

test_clock_jump_does_not_refuse_a_read() {
  local home out
  home=$(new_home progress-exhaust)
  forge_home "$home"
  wrap_forge "$home"
  mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
  /bin/date +%s > "$home/forge/clock"
  printf 'exhaust\n' > "$home/forge/fault"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll failed after a clock leap'
  [ -z "$out" ] || fail "a clock leap printed a failure: $out"
  grep -F 'api repos/o/r/pulls/8' "$home/forge/calls" >/dev/null \
    || fail 'poll never started the observation'
  jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'wall-clock jump refused a healthy observation'
  [ ! -s "$home/state/.wake-queue" ] || fail 'routine progress handling enqueued a wake'
  pass 'a wall-clock jump does not refuse a healthy observation'
}

test_genuine_failure_after_clock_jump_is_unavailable() {
  local home out
  home=$(new_home genuine-failure)
  forge_home "$home"
  wrap_forge "$home"
  mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
  /bin/date +%s > "$home/forge/clock"
  printf 'fail-late\n' > "$home/forge/fault"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll failed on a genuine forge failure'
  [ "$out" = 'contributions: observation unavailable for https://github.com/o/r/pull/8' ] \
    || fail "a genuine forge failure after a clock jump was swallowed: $out"
  jq -e --arg now "$NOW" '.records[0].checked_at == $now
    and .records[0].error == "forge observation unavailable or changed during read"' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'a genuine forge failure left no error evidence'
  pass 'a genuine forge failure still records the error and wakes after a clock jump'
}

test_shared_url_observed_once() {
  local mode home out calls expected
  for mode in ok fail head; do
    home=$(new_home "shared-once-$mode")
    forge_home "$home"
    wrap_forge "$home"
    printf -- '- [ ] duplicate - Filed https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
    printf '%s\n' "$mode" > "$home/forge/fault"
    out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail "shared-owner poll failed ($mode)"
    calls=$(grep -cFx 'api repos/o/r/pulls/8' "$home/forge/calls")
    [ "$calls" = 1 ] || fail "a URL owned by two tasks was observed $calls times in one poll ($mode)"
    if [ "$mode" = ok ]; then
      expected=null
      [ -z "$out" ] || fail "a healthy shared observation printed: $out"
    else
      expected='"forge observation unavailable or changed during read"'
      [ "$out" = 'contributions: observation unavailable for https://github.com/o/r/pull/8' ] \
        || fail "a shared unavailable observation did not wake exactly once ($mode): $out"
    fi
    for task in delivery duplicate; do
      jq -e --arg now "$NOW" --argjson error "$expected" '.records[0].checked_at == $now and .records[0].error == $error' \
        "$home/data/$task/contributions.json" >/dev/null || fail "owner $task did not receive the shared result ($mode)"
    done
  done
  pass 'a URL owned by two tasks is observed once and every owner receives the result'
}

test_terminal_contribution_settles() {
  local mode home out later=2026-09-17T08:00:00Z
  for mode in merged closed; do
    home=$(new_home "terminal-$mode")
    forge_home "$home"
    wrap_forge "$home"
    printf '%s\n' "$mode" > "$home/forge/state"
    mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
    out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail "terminal observation poll failed ($mode)"
    [ -z "$out" ] || fail "a $mode observation printed: $out"
    jq -e --arg now "$NOW" --arg mode "$mode" '.records[0] | .checked_at == $now and .error == null and .observation.state == $mode' \
      "$home/data/delivery/contributions.json" >/dev/null || fail "a $mode observation was not recorded once without error"
    cp "$home/data/delivery/contributions.json" "$home/prior.json"
    : > "$home/forge/calls"
    printf 'down\n' > "$home/forge/fault"
    out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll) \
      || fail "poll after a $mode observation failed"
    [ -z "$out" ] || fail "a $mode contribution woke again when a later read would fail: $out"
    [ ! -s "$home/forge/calls" ] || fail "a $mode contribution was re-read: $(cat "$home/forge/calls")"
    cmp -s "$home/prior.json" "$home/data/delivery/contributions.json" \
      || fail "a $mode contribution record changed after it settled: $(cat "$home/data/delivery/contributions.json")"
    [ ! -s "$home/state/.wake-queue" ] || fail "a $mode contribution enqueued a wake"
    NOW=$later bearings "$home" | jq -e '.contributions.checked == 1 and .contributions.counts.nobody == 1
      and .contributions.complete == true' >/dev/null \
      || fail "a settled $mode contribution expired into fleet work"
  done
  home=$(new_home terminal-legacy-error)
  forge_home "$home"
  wrap_forge "$home"
  mutate_record "$home" delivery '.records[0].observation.state="merged" | .records[0].error="forge observation unavailable or changed during read"'
  printf 'down\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'poll of an error-stamped merged record failed'
  [ -z "$out" ] || fail "an error-stamped merged record woke again: $out"
  [ ! -s "$home/forge/calls" ] || fail 'an error-stamped merged record was re-read'
  jq -e --arg at "$NOW" '.records[0] | .error == null and .checked_at == $at and .observation.state == "merged"' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'an error-stamped merged record did not settle'
  pass 'a merged or closed contribution settles once, is not re-read, and never wakes again'
}

test_late_owner_inherits_terminal_observation() {
  local home out later=2026-09-17T08:00:00Z
  home=$(new_home terminal-late-owner)
  forge_home "$home"
  wrap_forge "$home"
  printf 'merged\n' > "$home/forge/state"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'initial terminal observation poll failed'
  cp "$home/data/delivery/contributions.json" "$home/final.json"
  printf -- '- [ ] duplicate - Filed https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  : > "$home/forge/calls"
  printf 'down\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'late-owner terminal poll failed'
  [ -z "$out" ] || fail "a late owner reactivated a terminal contribution: $out"
  [ ! -s "$home/forge/calls" ] || fail 'a late owner triggered a terminal forge read'
  jq -e --slurpfile final "$home/final.json" '
    .records[0] as $late | $final[0].records[0] as $terminal
    | $late.error == null and $late.pending == [] and $late.notified == []
    and $late.checked_at == $terminal.checked_at and $late.observation == $terminal.observation' \
    "$home/data/duplicate/contributions.json" >/dev/null \
    || fail 'a late owner did not inherit the settled terminal observation'
  [ ! -s "$home/state/.wake-queue" ] || fail 'a late owner terminal record enqueued a wake'
  pass 'a late owner inherits a terminal observation without a forge read or wake'
}

test_interrupted_multi_owner_poll_settles_every_owner() {
  local home later=2026-09-17T08:00:00Z
  home=$(new_home multi-owner-open)
  forge_home "$home"
  wrap_forge "$home"
  record "$home" duplicate 8 open mergeable
  mutate_record "$home" duplicate '.records[0].pending=[{token:"evt-1"}] | .records[0].notified=["evt-0"]
    | .records[0].checked_at="2026-09-15T08:00:00Z"'
  mutate_record "$home" delivery ".records[0].observation.state=\"merged\" | .records[0].observation.head=\"$HEAD_B\""
  printf 'down\n' > "$home/forge/fault"
  with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll >/dev/null \
    || fail 'interrupted multi-owner poll failed'
  [ ! -s "$home/forge/calls" ] || fail 'a known terminal URL triggered a forge read'
  jq -e --slurpfile terminal "$home/data/delivery/contributions.json" '.records[0] | .observation.state == "merged"
    and .observation == $terminal[0].records[0].observation
    and .error == null and .checked_at == $terminal[0].records[0].checked_at
    and .pending == [{token:"evt-1"}] and .notified == ["evt-0"]' \
    "$home/data/duplicate/contributions.json" >/dev/null \
    || fail "an owner whose saved row stayed open did not converge on the known terminal observation: $(cat "$home/data/duplicate/contributions.json")"

  home=$(new_home multi-owner-errored)
  forge_home "$home"
  wrap_forge "$home"
  record "$home" duplicate 8 open mergeable
  mutate_record "$home" duplicate '.records[0].error="forge observation unavailable or changed during read"'
  mutate_record "$home" delivery ".records[0].observation.state=\"merged\" | .records[0].observation.head=\"$HEAD_B\""
  printf 'down\n' > "$home/forge/fault"
  with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll >/dev/null \
    || fail 'interrupted multi-owner poll (errored owner) failed'
  [ ! -s "$home/forge/calls" ] || fail 'a known terminal URL triggered a forge read (errored owner)'
  jq -e --slurpfile terminal "$home/data/delivery/contributions.json" '.records[0] | .observation.state == "merged"
    and .observation == $terminal[0].records[0].observation and .error == null' \
    "$home/data/duplicate/contributions.json" >/dev/null \
    || fail "an errored owner did not converge on the known terminal observation: $(cat "$home/data/duplicate/contributions.json")"
  pass 'a retry converges every owner whose saved row is not terminal, keeping its own acknowledgement state'
}

test_done_task_open_pr_still_observed() {
  local home later=2026-09-17T08:00:00Z
  home=$(new_home done-open)
  forge_home "$home"
  wrap_forge "$home"
  rm "$home/data/delivery/contributions.json"
  printf '# Backlog\n\n## Queued\n\n## Done\n- [x] delivery - Shipped https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' \
    > "$home/data/backlog.md"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'poll of a done task failed'
  printf '%s\n' "$HEAD_B" > "$home/forge/head"
  with_home "$home" env FM_CONTRIBUTIONS_NOW="$later" "$ROOT/bin/fm-contributions.sh" poll >/dev/null \
    || fail 'second poll of a done task failed'
  [ "$(grep -cFx 'api repos/o/r/pulls/8' "$home/forge/calls")" = 2 ] \
    || fail 'an open PR linked from a done task was not observed on every poll'
  jq -e --arg head "$HEAD_B" --arg at "$later" '.records[0] | .checked_at == $at and .error == null
    and .observation.state == "open" and .observation.head == $head' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'an open PR on a done task did not track its current head'
  pass 'an open PR linked from a done task keeps being observed'
}

test_all_urls_are_attempted_without_reservation() {
  local home out task
  home=$(new_home no-reservation)
  forge_home "$home"
  wrap_forge "$home"
  printf -- '- [ ] filed - Measured defect https://github.com/o/r/issues/9 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  /bin/date +%s > "$home/forge/clock"
  printf 'reserve\n' > "$home/forge/fault"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll failed'
  [ -z "$out" ] || fail "healthy reads printed unavailable: $out"
  for task in filed delivery; do
    jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null' \
      "$home/data/$task/contributions.json" >/dev/null || fail "remaining wall time deferred $task"
  done
  pass 'all live URLs are attempted without a derived observation reserve'
}

test_three_second_pr_reads_complete_fresh_in_one_cycle() {
  local home out
  home=$(new_home three-second-pr)
  forge_home "$home"
  wrap_forge "$home"
  mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z" | .records[0].error="forge observation unavailable or changed during read"'
  printf 'latency\n' > "$home/forge/fault"
  out=$(with_home "$home" env FORGE_LATENCY=3 "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'a 3-second-read PR observation failed'
  [ -z "$out" ] || fail "a fresh 3-second-read PR observation woke: $out"
  jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null' \
    "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'a 3-second-read PR observation was not fresh within one cycle'
  pass 'eight 3-second PR reads complete as one coherent observation'
}

test_progressing_reads_survive_fivefold_slowdown() {
  local home out factor
  for factor in 1 5; do
    home=$(new_home "slow-progress-$factor")
    forge_home "$home"
    wrap_forge "$home"
    mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
    printf 'progress\n' > "$home/forge/fault"
    out=$(with_home "$home" env FORGE_PROGRESS_DELAY="0.$factor" \
      "$ROOT/bin/fm-contributions.sh" poll) || fail 'slow progressing read failed'
    [ -z "$out" ] || fail "slow progressing read printed unavailable: $out"
    jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null' \
      "$home/data/delivery/contributions.json" >/dev/null || fail "${factor}x read was not observed"
  done
  pass 'forge reads complete at 1x and 5x with real descendant CPU progress'
}

test_first_unknown_read_defers_the_rest_of_the_pass() {
  local home out task pass child
  home=$(new_home unknown-defers)
  forge_home "$home"
  wrap_forge "$home"
  record "$home" second 9 open mergeable
  record "$home" third 10 open mergeable
  for task in delivery second third; do
    cp "$home/data/$task/contributions.json" "$home/prior-$task.json"
  done
  printf 'silent\n' > "$home/forge/fault"
  for pass in 1 2; do
    out=$(with_home "$home" env FM_DURATION_FILE="$home/empty-durations.jsonl" "$ROOT/bin/fm-contributions.sh" poll) \
      || fail "pass $pass failed"
    [ -z "$out" ] || fail "an unknown pass printed unavailable: $out"
    [ "$(wc -l < "$home/forge/calls" | tr -d '[:space:]')" = "$pass" ] \
      || fail "pass $pass did not make exactly one dial: $(cat "$home/forge/calls")"
    IFS= read -r child < "$home/forge/hung-pid"
    ! kill -0 "$child" 2>/dev/null || fail 'the silent forge read survived its read stop'
    for task in delivery second third; do
      cmp -s "$home/prior-$task.json" "$home/data/$task/contributions.json" \
        || fail "pass $pass changed the $task row it never observed"
    done
  done
  [ ! -s "$home/state/.wake-queue" ] || fail 'an unknown pass enqueued a failure wake'
  pass 'after the first unknown read a pass dials nothing more, keeps every row, and the next pass dials again'
}

test_always_silent_url_does_not_starve_the_others() {
  local home out task pass now child
  home=$(new_home silent-one)
  forge_home "$home"
  wrap_forge "$home"
  record "$home" second 9 open mergeable
  record "$home" third 10 open mergeable
  printf 'silent-9\n' > "$home/forge/fault"
  for pass in 1 2 3; do
    now=$(jq -nr --arg now "$NOW" --argjson shift "$(( (pass - 1) * 300 ))" '$now | fromdateiso8601 + $shift | todateiso8601')
    for task in delivery third; do
      mutate_record "$home" "$task" '.records[0].checked_at="2026-09-15T08:00:00Z"'
    done
    cp "$home/data/second/contributions.json" "$home/prior-second.json"
    out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW="$now" FM_DURATION_FILE="$home/empty-durations.jsonl" \
      "$ROOT/bin/fm-contributions.sh" poll) || fail "pass $pass failed"
    [ -z "$out" ] || fail "pass $pass printed unavailable: $out"
    cmp -s "$home/prior-second.json" "$home/data/second/contributions.json" \
      || fail "pass $pass rewrote the always-silent URL's row"
    [ "$pass" -gt 1 ] || continue
    for task in delivery third; do
      jq -e --arg now "$now" '.records[0] | .checked_at == $now and .error == null' \
        "$home/data/$task/contributions.json" >/dev/null || fail "pass $pass starved $task behind the always-silent URL"
    done
    IFS= read -r child < "$home/forge/hung-pid"
    ! kill -0 "$child" 2>/dev/null || fail 'the silent forge read survived its read stop'
  done
  [ ! -s "$home/state/.wake-queue" ] || fail 'an unknown read enqueued a failure wake'
  pass 'one always-silent URL stays unknown while every other URL is refreshed on every later pass'
}

test_stop_while_writing_the_order_leaves_no_temporary() {
  local home real_cut pid
  home=$(new_home order-stop)
  forge_home "$home"
  real_cut=$(command -v cut)
  # Pause the poll inside its order write, after the temporary exists.
  cat > "$home/fakebin/cut" <<SH
#!/usr/bin/env bash
case "\$*" in "-f1 "*live.tsv) : > '$home/in-order-write'; sleep 3 ;; esac
exec '$real_cut' "\$@"
SH
  chmod +x "$home/fakebin/cut"
  # shellcheck disable=SC2016 # The child shell expands its own PID and arguments.
  with_home "$home" bash -c 'printf "%s\n" "$$" > "$1"; exec "$2" poll' _ "$home/poll.pid" "$ROOT/bin/fm-contributions.sh" \
    > "$home/poll.out" 2> "$home/poll.err" &
  fm_test_wait_until --while-alive "$!" -- test -e "$home/in-order-write" || fail "the poll never reached its order write: $(cat "$home/poll.err")"
  IFS= read -r pid < "$home/poll.pid"
  kill -TERM "$pid" 2>/dev/null || true
  wait || true
  ! compgen -G "$home/state/.contributions-deferred.*" >/dev/null \
    || fail "a stopped poll left its order temporary: $(ls "$home/state")"
  pass 'a poll stopped while writing its order leaves no temporary file in state'
}

test_retired_pr_poll_starts_a_new_stop_episode() {
  local home
  home=$(new_home pr-poll-episode)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not arm the PR poll'
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$home/silent.sh"
  # shellcheck disable=SC2016 # The child watcher shell expands its own arguments.
  with_home "$home" bash -c '
      . "$1"
      WATCHER_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      watcher_beat force
      CHECK_TIMEOUT=1
      run_check_capture delivery "$2" || exit 21
      [ -n "$FM_CHECK_STOP_NOTICE" ] || exit 22
      fm_pr_poll_snapshot_capture "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" || exit 29
      fm_pr_poll_retirement_publish "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" merged || exit 27
      fm_pr_poll_retirement_recover_one "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" || exit 28
      [ ! -e "$STATE/delivery.check.sh" ] || exit 23
      "$3" delivery https://github.com/o/r/pull/8 >/dev/null || exit 24
      run_check_capture delivery "$2" || exit 25
      [ -n "$FM_CHECK_STOP_NOTICE" ] || exit 26
    ' _ "$ROOT/bin/fm-watch.sh" "$home/silent.sh" "$ROOT/bin/fm-pr-check.sh" > "$home/watch.out" 2> "$home/watch.err" \
    || fail "a PR poll retired and re-armed before any sweep did not start a new stop episode: $(cat "$home/watch.err")"
  pass 'a PR poll retired and re-armed before any sweep starts a new stop episode'
}

# Every disarm or retirement path must end a check's stop episode, so the check's
# first stop after a re-arm still reaches firstmate. A new disarm or retirement
# path must be added to this table.
test_every_disarm_path_starts_a_new_stop_episode() {
  local row home failed=
  write_disarm_runner() {  # <path>
    cat > "$1" <<'SH'
#!/usr/bin/env bash
# <watcher> <repo-root> <row> <silent-check> <home> <base-path>
. "$1"
ROOT=$2 ROW=$3 SILENT=$4 HOME_DIR=$5 BASE_PATH=$6
WATCHER_PID=$$
trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
watcher_beat force
CHECK_TIMEOUT=1
x_mode() {  # on|off
  grep -v '^FMX_PAIRING_TOKEN=' "$HOME_DIR/.env" > "$HOME_DIR/.env.next" || true
  [ "$1" = off ] || printf 'FMX_PAIRING_TOKEN=tok-episode\n' >> "$HOME_DIR/.env.next"
  mv -f -- "$HOME_DIR/.env.next" "$HOME_DIR/.env"
  env -u FM_ROOT_OVERRIDE PATH="$BASE_PATH" "$ROOT/bin/fm-bootstrap.sh"
}
row_arm() {
  case "$ROW" in
    copy-sweep) "$ROOT/bin/fm-copy-sweep.sh" arm ;;
    startup-growth) "$ROOT/bin/fm-startup-growth-check.sh" arm ;;
    mail) "$ROOT/bin/fm-mail-check.sh" arm ;;
    tool-updates) "$ROOT/bin/fm-tool-update-check.sh" arm ;;
    contributions) "$ROOT/bin/fm-contributions.sh" arm ;;
    custom)
      printf '#!/usr/bin/env bash\nexit 0\n' > "$STATE/custom.check.sh" && chmod 0700 "$STATE/custom.check.sh" \
        && "$ROOT/bin/fm-check-register.sh" custom ;;
    delivery) "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 ;;
    x-watch) x_mode on && [ -e "$STATE/x-watch.check.sh" ] ;;
    task-x1)
      printf '#!/usr/bin/env bash\nexit 0\n' > "$STATE/task-x1.check.sh" && chmod 0700 "$STATE/task-x1.check.sh" \
        && "$ROOT/bin/fm-check-register.sh" task-x1 ;;
  esac > /dev/null 2>&1
}
row_disarm() {
  case "$ROW" in
    copy-sweep) "$ROOT/bin/fm-copy-sweep.sh" disarm ;;
    startup-growth) "$ROOT/bin/fm-startup-growth-check.sh" disarm ;;
    mail) "$ROOT/bin/fm-mail-check.sh" disarm ;;
    tool-updates) "$ROOT/bin/fm-tool-update-check.sh" disarm ;;
    contributions|custom) "$ROOT/bin/fm-check-unregister.sh" "$ROW" ;;
    delivery)
      fm_pr_poll_snapshot_capture "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" \
        && fm_pr_poll_retirement_publish "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" merged \
        && fm_pr_poll_retirement_recover_one "$STATE" delivery "$SCRIPT_DIR/fm-pr-poll.sh" ;;
    x-watch) x_mode off && [ ! -e "$STATE/x-watch.check.sh" ] ;;
    task-x1) "$ROOT/bin/fm-teardown.sh" task-x1 ;;
  esac > /dev/null 2>&1
}
row_arm || exit 20
run_check_capture "$ROW" "$SILENT" || exit 21
[ -n "$FM_CHECK_STOP_NOTICE" ] || exit 22
row_disarm || exit 23
row_arm || exit 24
run_check_capture "$ROW" "$SILENT" || exit 25
[ -n "$FM_CHECK_STOP_NOTICE" ] || exit 26
SH
  }
  for row in copy-sweep startup-growth mail tool-updates contributions custom delivery x-watch teardown; do
    if [ "$row" = teardown ]; then
      # Teardown retires a whole task, so this row uses the teardown suite's task fixture.
      (
        base_path=$PATH
        # shellcheck source=/dev/null
        . "$ROOT/tests/fm-teardown-helpers.sh"
        case_dir=$(make_case disarm-path-teardown)
        write_meta "$case_dir" no-mistakes ship
        printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
        seed_backlog_in_flight "$case_dir"
        printf '#!/usr/bin/env bash\nsleep 30\n' > "$case_dir/silent.sh"
        write_disarm_runner "$case_dir/disarm-path.sh"
        FM_HOME="$case_dir/primary-home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" \
          FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" \
          PATH="$case_dir/fakebin:$base_path" \
          bash "$case_dir/disarm-path.sh" "$ROOT/bin/fm-watch.sh" "$ROOT" task-x1 "$case_dir/silent.sh" "$case_dir" "$base_path" \
          > "$case_dir/disarm-path.out" 2> "$case_dir/disarm-path.err"
      ) || failed="$failed $row(rc=$?)"
      continue
    fi
    home=$(new_home "disarm-path-$row")
    forge_home "$home"
    printf '%s\n' 'FM_MAIL_USER=test@example.invalid' 'FM_MAIL_PASS=test-pass' \
      'FM_IMAP_HOST=imap.test.invalid' 'FM_SMTP_HOST=smtp.test.invalid' > "$home/.env"
    printf '{"tools":[{"name":"herdr","command":"herdr"}]}\n' > "$home/config/watched-tools.json"
    printf '#!/usr/bin/env bash\nsleep 30\n' > "$home/silent.sh"
    write_disarm_runner "$home/disarm-path.sh"
    with_home "$home" bash "$home/disarm-path.sh" "$ROOT/bin/fm-watch.sh" "$ROOT" "$row" "$home/silent.sh" "$home" "$PATH" \
      > "$home/disarm-path.out" 2> "$home/disarm-path.err" || failed="$failed $row(rc=$?)"
  done
  [ -z "$failed" ] || fail "these disarm or retirement paths kept the old stop episode or failed:$failed"
  pass 'every disarm or retirement path starts a new stop episode after a re-arm before any sweep'
}

test_unsupported_url_first_does_not_abort_the_pass() {
  local home pass now
  home=$(new_home unsupported-first)
  forge_home "$home"
  printf -- '- [ ] unsupported - Filed https://gitlab.com/o/r/-/merge_requests/2 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  # Two neighbouring five-minute buckets put each URL first once.
  for pass in 1 2; do
    now=$(jq -nr --arg now "$NOW" --argjson shift "$(( (pass - 1) * 300 ))" '$now | fromdateiso8601 + $shift | todateiso8601')
    mutate_record "$home" delivery '.records[0].checked_at="2026-09-15T08:00:00Z"'
    with_home "$home" env FM_CONTRIBUTIONS_NOW="$now" "$ROOT/bin/fm-contributions.sh" poll >/dev/null \
      || fail "pass $pass aborted with an unsupported URL in the rotation"
    jq -e --arg now "$now" '.records[0] | .checked_at == $now and .error == null' \
      "$home/data/delivery/contributions.json" >/dev/null || fail "pass $pass skipped the GitHub URL beside an unsupported one"
  done
  pass 'an unsupported URL in either rotation position leaves the pass and its GitHub URL intact'
}

test_quota_reason_is_the_refusal_line() {
  local home f out
  home=$(new_home quota-reason)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register the owned delivery'
  registered_checks "$home" >/dev/null
  # A copy of bin whose REST helper writes another diagnostic line first, as the
  # shared progress runner can on the same stream.
  mkdir -p "$home/bin-copy"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$home/bin-copy/${f##*/}"; done
  rm "$home/bin-copy/fm-gh-rest.sh"
  # shellcheck disable=SC2016 # The wrapper expands its own arguments.
  printf '#!/usr/bin/env bash\nprintf "cpu_telemetry_unavailable: fixture diagnostic\\n" >&2\nexec %q "$@"\n' \
    "$ROOT/bin/fm-gh-rest.sh" > "$home/bin-copy/fm-gh-rest.sh"
  chmod +x "$home/bin-copy/fm-gh-rest.sh"
  out=$(GH_SHIM_REMAINING=500 with_home "$home" "$home/bin-copy/fm-contributions.sh" poll) || fail 'low-quota poll failed'
  assert_contains "$out" 'quota low (500 of 5000' 'the quota episode did not name the refusal'
  jq -e '.records[0].error | contains("quota low (") and (contains("cpu_telemetry") | not)' \
    "$home/data/delivery/contributions.json" >/dev/null \
    || fail "the stale reason was not the refusal line: $(jq -c '.records[0].error' "$home/data/delivery/contributions.json")"
  pass 'the quota reason is the refusal line, not another diagnostic on the same stream'
}

test_reads_record_their_samples_when_the_poll_ends() {
  local home
  home=$(new_home read-samples)
  forge_home "$home"
  with_home "$home" env FM_DURATION_FILE="$home/durations.jsonl" "$ROOT/bin/fm-contributions.sh" poll >/dev/null \
    || fail 'poll failed'
  jq -se '[.[] | select((.key // "") | startswith("contributions.read."))] | length > 0
    and all(.[]; .exit == 0)' "$home/durations.jsonl" >/dev/null \
    || fail "the poll recorded no read samples: $(cat "$home/durations.jsonl" 2>/dev/null)"
  pass 'a poll records the samples of its forge reads'
}

test_reads_are_independent_of_watcher_interval() {
  local home out
  home=$(new_home independent-read)
  forge_home "$home"
  wrap_forge "$home"
  printf 'latency\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CHECK_TIMEOUT=1 FORGE_LATENCY=2 "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll failed'
  [ -z "$out" ] || fail "poll printed unavailable: $out"
  jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'watcher interval cut an independent read'
  pass 'read supervision is not a sub-budget of the watcher interval'
}

test_watcher_stopped_check_rings_queued_row_next_pass() {
  local home child key result
  home=$(new_home watcher-stop-ring)
  forge_home "$home"
  record "$home" second 9 open mergeable
  with_home "$home" "$ROOT/bin/fm-contributions.sh" arm >/dev/null || fail 'arm failed'
  jq -n '[{id:12,user:{login:"maintainer"},author_association:"OWNER",
    body:"Please clarify the contract",html_url:"https://github.com/o/r/pull/8#issuecomment-12",
    updated_at:"2026-09-16T08:01:00Z",submitted_at:"2026-09-16T08:01:00Z"}]' > "$home/forge/comments.json"
  wrap_forge "$home"
  printf 'spin-second\n' > "$home/forge/fault"
  for result in stopped rings; do
    # FM_CHECK_ABSOLUTE_SECS is fm-watch.sh's own seam for its watcher-check extreme.
    # shellcheck disable=SC2016 # The child watcher shell expands its own arguments.
    with_home "$home" env FM_CHECK_ABSOLUTE_SECS="$([ "$result" = stopped ] && echo 20 || echo 21600)" bash -c '
        . "$1"
        WATCHER_PID=$$
        trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
        watcher_beat force
        run_check_capture contributions "$STATE/contributions.check.sh" || exit 21
        printf "%s\n" "$FM_CHECK_RESULT" > "$STATE/../result-$2.txt"
        if [ "$2" = stopped ]; then
          [ "$FM_CHECK_STATUS" = 124 ] && [ -z "$FM_CHECK_RESULT" ] || exit 22
        else
          [ "$FM_CHECK_STATUS" = 0 ] || exit 23
        fi
      ' _ "$ROOT/bin/fm-watch.sh" "$result" > "$home/watch-$result.out" 2> "$home/watch-$result.err" \
      || fail "$result pass failed: $(cat "$home/watch-$result.err")"
    if [ "$result" = stopped ]; then
      IFS= read -r child < "$home/forge/hung-pid"
      ! kill -0 "$child" 2>/dev/null || fail 'the spinning forge read survived the stopped check'
      key=$(awk -F '\t' '$3 == "check" && $4 ~ /^contribution-/ { print substr($4, 14); exit }' "$home/state/.wake-queue")
      [ -n "$key" ] || fail 'the stopped pass queued no contribution row before it was stopped'
      : > "$home/forge/fault"
    fi
  done
  grep -E "^contribution-wake: check: contributions [a-z]+ $key\$" "$home/result-rings.txt" >/dev/null \
    || fail "the next pass did not ring the row a stopped pass queued: $(cat "$home/result-rings.txt")"
  pass 'a contribution row queued by a pass the watcher stopped still rings on the next pass'
}

test_unavailable_forge_records_error_and_wakes_once_per_episode() { # genuine outage, two consecutive cycles
  local home out line='contributions: observation unavailable for https://github.com/o/r/pull/8'
  local error='"forge observation unavailable or changed during read"'
  home=$(new_home failure-episode)
  forge_home "$home"
  wrap_forge "$home"
  printf 'down\n' > "$home/forge/fault"
  poll_at() { with_home "$home" env FM_CONTRIBUTIONS_NOW="$1" "$ROOT/bin/fm-contributions.sh" poll || fail "poll at $1 failed"; }
  out=$(poll_at 2026-09-16T09:00:00Z)
  [ "$out" = "$line" ] || fail "the first failure of an episode did not wake: $out"
  out=$(poll_at 2026-09-16T10:00:00Z)
  [ -z "$out" ] || fail "an unchanged read failure woke again on the next cycle: $out"
  jq -e --argjson error "$error" '.records[0] | .checked_at == "2026-09-16T10:00:00Z" and .error == $error' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'a repeated read failure stopped recording its error'
  [ "$(grep -cFx 'api repos/o/r/pulls/8' "$home/forge/calls")" = 2 ] || fail 'a failing open PR stopped being observed'
  : > "$home/forge/fault"
  out=$(poll_at 2026-09-16T11:00:00Z)
  [ -z "$out" ] || fail "a successful read printed: $out"
  jq -e '.records[0].error == null' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'a successful read did not end the failure episode'
  printf 'down\n' > "$home/forge/fault"
  out=$(poll_at 2026-09-16T12:00:00Z)
  [ "$out" = "$line" ] || fail "a new failure after a successful read did not wake: $out"
  pass 'a genuinely unavailable forge records an error and wakes once per failure episode'
}

test_late_owner_keeps_failure_episode_suppressed() {
  local home out line='contributions: observation unavailable for https://github.com/o/r/pull/8'
  local error='forge observation unavailable or changed during read' task
  home=$(new_home late-owner-failure-episode)
  forge_home "$home"
  wrap_forge "$home"
  printf 'down\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T09:00:00Z "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'initial failing poll failed'
  [ "$out" = "$line" ] || fail "the initial failure did not wake: $out"
  printf -- '- [ ] duplicate - Filed https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T10:00:00Z "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'late-owner failing poll failed'
  [ -z "$out" ] || fail "a late owner restarted an unchanged failure episode: $out"
  for task in delivery duplicate; do
    jq -e --arg error "$error" '.records[0].error == $error' "$home/data/$task/contributions.json" >/dev/null \
      || fail "owner $task did not retain the shared failure evidence"
  done
  : > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T11:00:00Z "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'successful shared poll failed'
  [ -z "$out" ] || fail "a successful shared poll printed: $out"
  for task in delivery duplicate; do
    jq -e '.records[0].error == null' "$home/data/$task/contributions.json" >/dev/null \
      || fail "owner $task did not end the shared failure episode"
  done
  printf 'down\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T12:00:00Z "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'new shared failing poll failed'
  [ "$out" = "$line" ] || fail "a failure after shared recovery did not wake: $out"
  pass 'a late owner does not restart a shared forge failure episode'
}

test_retire_ends_observation_of_a_gone_contribution() {
  local home out line='contributions: observation unavailable for https://github.com/o/r/pull/8' url=https://github.com/o/r/pull/8
  home=$(new_home retire-gone)
  forge_home "$home"
  wrap_forge "$home"
  printf 'not-found\n' > "$home/forge/fault"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T09:00:00Z "$ROOT/bin/fm-contributions.sh" poll) || fail 'failing poll failed'
  [ "$out" = "$line" ] || fail "a gone repository did not raise the unavailable check: $out"
  bearings "$home" | jq -e '.contributions.known == 1 and .contributions.checked == 0
    and .contributions.complete == false and .contributions.proven_clear == false' >/dev/null \
    || fail 'an unreadable contribution did not hold coverage incomplete before retirement'
  with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-16T09:30:00Z "$ROOT/bin/fm-contributions.sh" retire delivery "$url" captain 'repository deleted' \
    || fail 'retire of an owned unreadable contribution failed'
  jq -e '.records[0].retired == {actor:"captain",reason:"repository deleted",at:"2026-09-16T09:30:00Z"}' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'retire did not record its provenance'
  : > "$home/forge/calls"
  for at in 2026-09-16T10:00:00Z 2026-09-16T10:05:00Z; do
    out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW="$at" "$ROOT/bin/fm-contributions.sh" poll) || fail "poll after retire failed at $at"
    [ -z "$out" ] || fail "a retired contribution still raised a check: $out"
  done
  [ ! -s "$home/forge/calls" ] || fail "a retired contribution stayed in rotation: $(cat "$home/forge/calls")"
  bearings "$home" | jq -e '.contributions.known == 0 and .contributions.checked == 0
    and .contributions.complete == true and .contributions.proven_clear == true' >/dev/null \
    || fail 'a retired contribution still counted against coverage despite its backlog link'
  pass 'retire stops the unavailable check, leaves rotation and restores complete coverage'
}

test_late_owner_of_a_retired_final_contribution_is_not_retired() {
  local home out
  home=$(new_home retire-late-owner)
  forge_home "$home"
  wrap_forge "$home"
  mutate_record "$home" delivery '.records[0].observation.state="merged"
    | .records[0].retired={actor:"captain",reason:"repository deleted",at:"2026-09-16T09:30:00Z"}'
  record "$home" duplicate 8 merged mergeable
  mutate_record "$home" duplicate '.records[0].error="forge observation unavailable or changed during read"'
  printf -- '- [ ] late - Filed https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  out=$(with_home "$home" env FM_CONTRIBUTIONS_NOW=2026-09-17T08:00:00Z "$ROOT/bin/fm-contributions.sh" poll) || fail 'late-owner poll failed'
  [ -z "$out" ] || fail "a late owner of a retired final contribution printed: $out"
  [ ! -s "$home/forge/calls" ] || fail 'a known final contribution triggered a forge read'
  jq -e '.records[0] | .retired == null and .observation.state == "merged" and .error == null' \
    "$home/data/late/contributions.json" >/dev/null || fail 'a late owner inherited another task'"'"'s retirement'
  jq -e '.records[0].retired.reason == "repository deleted"' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'settling a late owner changed the retired record'
  with_home "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input > "$home/input.json" || fail 'contribution input failed'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" snapshot "$home/input.json" --all | jq -e '.rows[0].tasks == ["duplicate","late"]' >/dev/null \
    || fail 'a late owner settled beside a retired final record left known'
  pass 'a late owner settled beside a retired final record stays unretired and known'
}

test_retire_is_idempotent_and_refuses_unknown_pairs() {
  local home url=https://github.com/o/r/pull/8 before err
  home=$(new_home retire-refusals)
  forge_home "$home"
  retire() { with_home "$home" "$ROOT/bin/fm-contributions.sh" retire "$@"; }
  retire delivery "$url" fleet 'repository deleted' >/dev/null 2>&1 && fail 'retire accepted the fleet as its actor'
  jq -e '.records[0].retired == null' "$home/data/delivery/contributions.json" >/dev/null || fail 'a fleet retire changed the record'
  retire delivery "$url" captain 'repository deleted' >/dev/null || fail 'first retire failed'
  before=$(cat "$home/data/delivery/contributions.json")
  retire delivery "$url" captain 'second reason' >/dev/null || fail 'repeating a retire was refused'
  [ "$(cat "$home/data/delivery/contributions.json")" = "$before" ] || fail 'repeating a retire rewrote its first provenance'
  printf -- '- [ ] linked - Linked only https://github.com/o/r/pull/30 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  err=$(retire linked https://github.com/o/r/pull/30 captain gone 2>&1) && fail 'retire created a record for an unobserved pair'
  case "$err" in *'not recorded for this durable task'*) ;; *) fail "unrecorded-pair refusal was unclear: $err" ;; esac
  [ ! -e "$home/data/linked/contributions.json" ] || fail 'a refused retire created a record'
  retire other "$url" captain gone >/dev/null 2>&1 && fail 'retire accepted a task that does not own the URL'
  record "$home" queued 31 open mergeable
  retire queued https://github.com/o/r/pull/31 owner gone >/dev/null 2>&1 && fail 'retire accepted an unknown actor'
  retire queued https://github.com/o/r/pull/31 captain '' >/dev/null 2>&1 && fail 'retire accepted an empty reason'
  retire queued https://github.com/o/r/pull/31 captain ' 	 ' >/dev/null 2>&1 && fail 'retire accepted a whitespace-only reason'
  retire queued https://github.com/o/r/pull/31 captain >/dev/null 2>&1 && fail 'retire accepted a missing reason'
  mutate_record "$home" queued '.records[0].pending=[{token:"comment:1:x",type:"comment"}]'
  retire queued https://github.com/o/r/pull/31 captain gone >/dev/null 2>&1 && fail 'retire dropped an unacknowledged signal'
  jq -e '.records[0].retired == null' "$home/data/queued/contributions.json" >/dev/null || fail 'a refused retire changed the record'
  pass 'retire is idempotent and refuses non-captain, unknown, malformed and signal-bearing pairs'
}

test_repeated_poll_reads_unchanged_prs_conditionally() {
  local home first
  home=$(new_home conditional-poll)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register the owned delivery'
  : > "$home/forge/shim.log"
  registered_checks "$home" >/dev/null
  first=$(shim_count "$home" counted)
  [ "$first" -ge 7 ] || fail "the first sweep made only $first counted REST reads"
  : > "$home/forge/shim.log"
  registered_checks "$home" >/dev/null
  [ "$(shim_count "$home" counted)" = 0 ] \
    || fail "an unchanged PR was re-read with $(shim_count "$home" counted) counted REST calls on the second sweep"
  [ "$(shim_count "$home" not-modified)" = "$first" ] \
    || fail "the second sweep answered $(shim_count "$home" not-modified) of $first REST reads with a 304"
  jq -e '.records[0].error == null and .records[0].observation.head == "'"$HEAD_A"'"' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'cached reads did not yield the same observation'
  printf '[{"id":12,"user":{"login":"maintainer"},"author_association":"OWNER","body":"changed","html_url":"https://github.com/o/r/pull/8#issuecomment-12","updated_at":"2026-09-16T08:01:00Z"}]\n' \
    > "$home/forge/comments.json"
  registered_checks "$home" >/dev/null
  jq -e '.records[0].pending | length == 1' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'a changed resource was served from the cache instead of being read'
  pass 'a repeated poll answers unchanged PR reads with 304s and still sees a changed resource'
}

test_low_quota_poll_keeps_last_observation_marked_stale() {
  local home out before reset
  home=$(new_home low-quota)
  forge_home "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register the owned delivery'
  registered_checks "$home" >/dev/null
  jq -e '.records[0].error == null' "$home/data/delivery/contributions.json" >/dev/null || fail 'healthy sweep recorded an error'
  # A sweep whose own responses report 500 of 5000 left crosses the floor mid-observation: the reads still to come
  # are refused before any network call, the last observation is kept, and the episode is announced once.
  out=$(GH_SHIM_REMAINING=500 with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'sweep reporting low quota failed'
  reset=$(jq -r .reset "$home/state/gh-ratelimit.core.json")
  assert_contains "$out" 'quota low (500 of 5000' 'the sweep that crossed the floor did not state the remaining quota'
  assert_contains "$out" "$(jq -rn --argjson r "$reset" '$r | todate')" 'the sweep did not state the reset time'
  jq -e --arg head "$HEAD_A" '.records[0].observation.head == $head and (.records[0].error | contains("quota low"))' \
    "$home/data/delivery/contributions.json" >/dev/null || fail 'the last observation was not kept and marked stale with the reason'
  set_quota "$home" 400 "$reset"
  before=$(wc -l < "$home/forge/shim.log")
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'repeat low-quota poll failed'
  [ -z "$out" ] || fail "the low-quota episode was announced twice: $out"
  assert_equals "$before" "$(wc -l < "$home/forge/shim.log")" 'a poll below the floor still called the forge'
  jq -e '.records[0].error | contains("400 of 5000")' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'the stale reason did not track changed quota within the episode'
  set_quota "$home" 300 "$((reset + 3600))"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'new low-quota window poll failed'
  assert_contains "$out" 'quota low (300 of 5000' 'a new reset window did not announce its low-quota episode'
  before=$(wc -l < "$home/forge/shim.log")
  with_home "$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input > "$home/input.json" \
    || fail 'could not build the contribution input'
  with_home "$home" "$ROOT/bin/fm-contributions.sh" snapshot "$home/input.json" --all \
    | jq -e '.complete == false and .checked == 0 and (.rows[0].reason | contains("quota low") and contains("resets at"))' >/dev/null \
    || fail 'the stale row does not carry the quota reason and reset time'
  # The window resets: the next sweep reads again and clears the mark.
  jq --argjson past "$(( $(date +%s) - 5 ))" '.reset = $past' "$home/state/gh-ratelimit.core.json" > "$home/state/rl.tmp" \
    && mv "$home/state/rl.tmp" "$home/state/gh-ratelimit.core.json"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll after the reset failed'
  [ "$(wc -l < "$home/forge/shim.log")" -gt "$before" ] || fail 'the sweep did not resume after the window reset'
  jq -e '.records[0].error == null' "$home/data/delivery/contributions.json" >/dev/null || fail 'the stale mark outlived the reset'
  pass 'below the floor the poll keeps the last observation stale with the reset time, once, and resumes after the reset'
}

test_failure_after_quota_episode_wakes() {
  local home out line='contributions: observation unavailable for https://github.com/o/r/pull/8'
  home=$(new_home failure-after-quota)
  forge_home "$home"
  wrap_forge "$home"
  with_home "$home" "$ROOT/bin/fm-pr-check.sh" delivery https://github.com/o/r/pull/8 >/dev/null \
    || fail 'could not register the owned delivery'
  registered_checks "$home" >/dev/null
  set_quota "$home" 400 "$(( $(date +%s) + 3600 ))"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'low-quota poll failed'
  assert_contains "$out" 'quota low (400 of 5000' 'the quota episode was not announced'
  jq -e '.records[0].error | contains("quota low")' "$home/data/delivery/contributions.json" >/dev/null \
    || fail 'the quota episode did not mark the record stale'
  # The window resets and the forge then fails for its own reason: that is a new failure episode.
  set_quota "$home" 400 "$(( $(date +%s) - 5 ))"
  printf 'down\n' > "$home/forge/fault"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'poll of a failing forge after the reset failed'
  [ "$out" = "$line" ] || fail "a genuine failure after a quota episode did not wake: $out"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'repeat poll of a failing forge failed'
  [ -z "$out" ] || fail "an unchanged read failure woke again on the next cycle: $out"
  pass 'a genuine forge failure after a quota-stale episode wakes once'
}

test_late_owners_keep_quota_episode_suppressed() {
  local home out before
  home=$(new_home late-quota-owners)
  forge_home "$home"
  GH_SHIM_REMAINING=400 with_home "$home" "$ROOT/bin/fm-gh-rest.sh" get repos/o/r >/dev/null \
    || fail 'could not seed a low-quota window'
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'initial low-quota poll failed'
  assert_contains "$out" 'quota low (400 of 5000' 'the initial quota episode was not announced'
  before=$(wc -l < "$home/forge/shim.log")
  printf -- '- [ ] aaa - Late owner https://github.com/o/r/pull/8 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  record "$home" tail 9 open mergeable
  cp "$home/data/tail/contributions.json" "$home/tail.prior.json"
  out=$(with_home "$home" "$ROOT/bin/fm-contributions.sh" poll) || fail 'late-owner low-quota poll failed'
  [ -z "$out" ] || fail "late owners restarted the same quota episode: $out"
  assert_equals "$before" "$(wc -l < "$home/forge/shim.log")" 'late-owner handling contacted the forge below the floor'
  jq -e '.records[0] | .checked_at == null and .observation == null and (.error | contains("400 of 5000"))' \
    "$home/data/aaa/contributions.json" >/dev/null || fail 'a late owner was not marked unmeasured'
  jq -e --slurpfile prior "$home/tail.prior.json" '
    .records[0] as $row | $prior[0].records[0] as $old
    | ($row.error | contains("400 of 5000")) and ($row | del(.error)) == ($old | del(.error))' \
    "$home/data/tail/contributions.json" >/dev/null || fail 'a late URL owner lost its observation or quota reason'
  pass 'late owners of the same or another URL inherit quota staleness without restarting its episode'
}

test_low_quota_wave_guards_graphql_and_marks_every_tail_owner() {
  local home out task mode
  NOW=2026-09-16T00:00:00Z
  for mode in quota-wave quota-deadline; do
    home=$(new_home "$mode-tail")
    forge_home "$home"
    wrap_forge "$home"
    record "$home" duplicate 8 open mergeable
    record "$home" tail 9 open mergeable
    record "$home" final 10 merged mergeable
    for task in delivery duplicate tail final; do
      cp "$home/data/$task/contributions.json" "$home/$task.prior.json"
    done
    /bin/date +%s > "$home/forge/clock"
    printf '%s\n' "$mode" > "$home/forge/fault"
    out=$(with_home "$home" env "$ROOT/bin/fm-contributions.sh" poll) \
      || fail 'poll crossing the quota floor after a parallel wave failed'
    assert_contains "$out" 'quota low (500 of 5000' 'the low-quota wave was not announced'
    assert_equals 7 "$(wc -l < "$home/forge/calls" | tr -d ' ')" 'a GraphQL or tail read escaped the quota floor'
    for task in delivery duplicate tail; do
      jq -e --slurpfile prior "$home/$task.prior.json" '
        .records[0] as $row | $prior[0].records[0] as $old
        | ($row.error | contains("quota low")) and ($row | del(.error)) == ($old | del(.error))' \
        "$home/data/$task/contributions.json" >/dev/null || fail "quota refusal changed or failed to mark owner $task"
    done
    cmp -s "$home/final.prior.json" "$home/data/final/contributions.json" || fail 'quota refusal changed a final observation'
  done
  pass 'a successful REST wave below the floor refuses GraphQL and marks every tail owner despite the budget reserve'
}

test_successful_issue_wave_marks_unmeasured_tail_owners() {
  local home out task
  NOW=2026-09-16T00:00:00Z
  home=$(new_home quota-issue-tail)
  forge_home "$home"
  printf -- '- [ ] filed - Issue https://github.com/o/r/issues/9 (repo: sample) (kind: ship)\n' >> "$home/data/backlog.md"
  with_home "$home" "$ROOT/bin/fm-contributions.sh" poll >/dev/null || fail 'initial issue poll failed'
  record "$home" duplicate 8 open mergeable
  record "$home" final 10 merged mergeable
  for task in delivery duplicate final; do
    cp "$home/data/$task/contributions.json" "$home/$task.prior.json"
  done
  wrap_forge "$home"
  /bin/date +%s > "$home/forge/clock"
  printf 'quota-issue\n' > "$home/forge/fault"
  NOW=2026-09-16T00:01:00Z
  out=$(with_home "$home" env "$ROOT/bin/fm-contributions.sh" poll) \
    || fail 'issue poll reporting low quota failed'
  assert_contains "$out" 'quota low (500 of 5000' 'a successful final issue wave hid the quota transition'
  assert_equals 3 "$(wc -l < "$home/forge/calls" | tr -d ' ')" 'a tail URL was read below the floor'
  jq -e --arg now "$NOW" '.records[0] | .checked_at == $now and .error == null and .observation.state == "open"' \
    "$home/data/filed/contributions.json" >/dev/null || fail 'the completed issue observation was not saved as measured'
  for task in delivery duplicate; do
    jq -e --slurpfile prior "$home/$task.prior.json" '
      .records[0] as $row | $prior[0].records[0] as $old
      | ($row.error | contains("quota low")) and ($row | del(.error)) == ($old | del(.error))' \
      "$home/data/$task/contributions.json" >/dev/null || fail "the successful issue wave failed to preserve and mark $task"
  done
  cmp -s "$home/final.prior.json" "$home/data/final/contributions.json" || fail 'a successful low-quota wave changed a final row'
  pass 'a completed issue stays measured while all unmeasured tail owners become quota-stale'
}

test_http_shim_preserves_backend_failures() {
  local home mode status
  home=$(new_home shim-failure)
  forge_home "$home"
  for mode in http passthrough nonapi; do
    case "$mode" in
      http) set -- api -i repos/o/r/unexpected ;;
      passthrough) set -- api repos/o/r/unexpected ;;
      nonapi) set -- release -i unexpected ;;
    esac
    : > "$home/forge/shim.log"
    status=0
    with_home "$home" "$home/fakebin/gh" "$@" > "$home/shim.out" 2> "$home/shim.err" || status=$?
    assert_equals 1 "$status" "$mode shim lost the backend's exit status"
    assert_contains "$(cat "$home/shim.err")" 'unexpected gh fixture call:' "$mode shim swallowed the backend's error"
    assert_equals '' "$(cat "$home/shim.out")" "$mode shim emitted a successful response for a backend failure"
    assert_equals "counted $*" "$(cat "$home/forge/shim.log")" "$mode shim did not log the failed call"
  done
  pass 'HTTP and passthrough shims preserve backend failures without a successful response'
}

failures=0
for test_name in test_actor_coverage test_stale_verdict test_unchecked_is_not_silence test_newest_check_has_no_verdict test_comment_wake test_review_wake test_inline_wake test_ready_issue_wake test_fresh_issue_requires_maintainer test_missing_lane_remains_missing test_partial_freshness_keeps_measured_rows test_malformed_record_cannot_prove_silence test_issue_timeline_and_exact_ack test_verdict_retains_judged_head test_verdict_actor_values_are_discoverable test_observed_replacement_refreshes_verdict test_unobserved_head_leaves_verdict_unknown test_away_yolo_is_fleet_work test_away_yolo_cross_home_is_fleet_work test_retired_and_unsupported_coverage test_unsupported_forge_is_not_fleet_work test_held_unsupported_forge_is_not_captain_work test_shared_contribution_signal_wakes_once test_watcher_keeps_diagnostics_separate_from_contribution_wakes test_expired_child_unsupported_forge_stays_unmeasured test_watcher_surfaces_new_contribution_once test_home_summary_coverage test_unreadable_pending_is_not_empty test_record_task_identity_matches_dirname_basename test_read_only_views_create_no_state test_clock_jump_does_not_refuse_a_read test_genuine_failure_after_clock_jump_is_unavailable test_shared_url_observed_once test_terminal_contribution_settles test_late_owner_inherits_terminal_observation test_interrupted_multi_owner_poll_settles_every_owner test_done_task_open_pr_still_observed test_all_urls_are_attempted_without_reservation test_three_second_pr_reads_complete_fresh_in_one_cycle test_progressing_reads_survive_fivefold_slowdown test_unsupported_url_first_does_not_abort_the_pass test_quota_reason_is_the_refusal_line test_reads_record_their_samples_when_the_poll_ends test_first_unknown_read_defers_the_rest_of_the_pass test_always_silent_url_does_not_starve_the_others test_stop_while_writing_the_order_leaves_no_temporary test_retired_pr_poll_starts_a_new_stop_episode test_every_disarm_path_starts_a_new_stop_episode test_reads_are_independent_of_watcher_interval test_watcher_stopped_check_rings_queued_row_next_pass test_unavailable_forge_records_error_and_wakes_once_per_episode test_late_owner_keeps_failure_episode_suppressed test_retire_ends_observation_of_a_gone_contribution test_late_owner_of_a_retired_final_contribution_is_not_retired test_retire_is_idempotent_and_refuses_unknown_pairs test_repeated_poll_reads_unchanged_prs_conditionally test_low_quota_poll_keeps_last_observation_marked_stale test_failure_after_quota_episode_wakes test_late_owners_keep_quota_episode_suppressed test_low_quota_wave_guards_graphql_and_marks_every_tail_owner test_successful_issue_wave_marks_unmeasured_tail_owners test_http_shim_preserves_backend_failures; do
  ( "$test_name" ) || failures=$((failures + 1))
done
[ "$failures" -eq 0 ] || fail "$failures contribution regressions"
