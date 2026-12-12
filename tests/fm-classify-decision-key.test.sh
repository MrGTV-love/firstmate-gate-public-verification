#!/usr/bin/env bash
# tests/fm-classify-decision-key.test.sh - decision-key position tolerance in
# the open-decisions fold (bin/fm-classify-lib.sh). A "[key=<slug>]" token is
# documented between the verb and the colon (needs-decision [key=x]: note), but
# workers commonly write the colon first (needs-decision: [key=x] note); that
# stated key must be honored, never silently folded into the shared "default"
# bucket where an answer can close the wrong record (issue #2109). Also covers
# status_line_verb's bracket-tag stripping: a remote secondmate reply prepends
# a "[corr=...]" correlation tag before (or without) "[key=...]", and every
# such tag before the colon must be stripped so the leading word is the bare
# verb, regardless of order or count. These tests drive the REAL
# status_line_verb / status_open_decisions / status_open_decisions_incremental
# functions over crafted status files and assert their folded output, never the
# fold's own source text. Also covers status_event_recorded: a recorded line
# stays recorded across a later resolved line for its key. Also covers
# status_key_closing_verb, which reports how
# the status side currently reads one key so a consumer can tell a settled key
# from one handed to a durable captain-held task (bin/fm-captain-hold.sh
# diverged). Cross-drain cursor persistence and the incremental
# cost bound live in tests/fm-wake-drain-open-decisions-cursor.test.sh; the
# drain wiring lives in tests/fm-wake-drain-open-decisions.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fm-timing-invariant-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-timing-invariant-helpers.sh"

# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-timing-lib.sh
. "$ROOT/bin/fm-timing-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-classify-decision-key-tests)

# Fresh per-case dir so each case's incremental cursor sidecar cannot leak into
# another case.
case_dir() {  # <name>
  local d="$TMP_ROOT/$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

# Assert the whole-file fold of <status-file> equals <expected>, and that the
# incremental fold agrees with it on the exact same input - the two consumption
# strategies must never diverge on what is open.
assert_fold() {  # <status-file> <expected> <label>
  local f=$1 expected=$2 label=$3 full incr
  full=$(status_open_decisions "$f")
  incr=$(status_open_decisions_incremental "$f")
  [ "$full" = "$expected" ] \
    || fail "$label: full fold mismatch: got '$full' want '$expected'"
  [ "$incr" = "$full" ] \
    || fail "$label: incremental fold diverged from the full fold: got '$incr' want '$full'"
}

test_stated_key_is_honored_in_both_positions() {
  local dir before after expected
  dir=$(case_dir positions)
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$dir/before.status"
  printf 'needs-decision: [key=api-shape] pick REST or RPC\n' > "$dir/after.status"
  expected=$(printf 'api-shape\tneeds-decision\tpick REST or RPC\n')

  assert_fold "$dir/before.status" "$expected" "documented before-colon form"
  assert_fold "$dir/after.status" "$expected" "colon-first form"

  # Equivalence is byte-for-byte: both positions yield the same key AND the
  # same note (a consumed note-head token is key metadata, not note text).
  before=$(status_open_decisions "$dir/before.status")
  after=$(status_open_decisions "$dir/after.status")
  [ "$before" = "$after" ] \
    || fail "the two key positions folded to different records: '$before' vs '$after'"
  pass "a stated [key=X] opens X whether it precedes or follows the verb colon"
}

test_bare_keyless_line_still_folds_to_default() {
  local dir
  dir=$(case_dir keyless)
  printf 'needs-decision: which color\n' > "$dir/bare.status"
  assert_fold "$dir/bare.status" "$(printf 'default\tneeds-decision\twhich color\n')" \
    "bare keyless line"

  # And a bare keyless resolution still closes it - the historical
  # one-open-decision-per-task behavior is unchanged.
  printf 'resolved: went with blue\n' >> "$dir/bare.status"
  assert_fold "$dir/bare.status" "" "bare keyless resolution"
  pass "a keyless needs-decision still opens and closes the default key"
}

test_resolution_closes_across_positions() {
  local dir
  dir=$(case_dir cross-close)
  # Opened colon-first, closed in the documented form (what fm-send's
  # --resolve-key writes): the exact failure from issue #2109.
  printf 'needs-decision: [key=seam-max-bound] pick the bound\n' > "$dir/a.status"
  printf 'resolved [key=seam-max-bound]: answered: use 4\n' >> "$dir/a.status"
  assert_fold "$dir/a.status" "" "documented resolution closing a colon-first open"

  # And the mirror: opened documented, closed colon-first.
  printf 'needs-decision [key=seam-max-bound]: pick the bound\n' > "$dir/b.status"
  printf 'resolved: [key=seam-max-bound] answered: use 4\n' >> "$dir/b.status"
  assert_fold "$dir/b.status" "" "colon-first resolution closing a documented open"
  pass "a resolution closes its decision regardless of either line's key position"
}

test_blocked_is_position_tolerant_like_needs_decision() {
  local dir expected
  dir=$(case_dir blocked)
  expected=$(printf 'creds\tblocked\twaiting on the deploy token\n')
  printf 'blocked [key=creds]: waiting on the deploy token\n' > "$dir/before.status"
  printf 'blocked: [key=creds] waiting on the deploy token\n' > "$dir/after.status"
  assert_fold "$dir/before.status" "$expected" "documented blocked form"
  assert_fold "$dir/after.status" "$expected" "colon-first blocked form"
  pass "blocked [key=X] opens X in both key positions"
}

test_two_colon_form_decisions_stay_distinct() {
  local dir expected
  dir=$(case_dir distinct)
  # The concrete hazard behind the silent collapse: two colon-form decisions on
  # one task used to share the default bucket, so answering one could close the
  # other. They must stay independently open and independently closable.
  printf 'needs-decision: [key=alpha] first question\n' > "$dir/t.status"
  printf 'needs-decision: [key=beta] second question\n' >> "$dir/t.status"
  expected=$(printf 'alpha\tneeds-decision\tfirst question\nbeta\tneeds-decision\tsecond question\n')
  assert_fold "$dir/t.status" "$expected" "two colon-form decisions"

  printf 'resolved [key=alpha]: answered: yes\n' >> "$dir/t.status"
  assert_fold "$dir/t.status" "$(printf 'beta\tneeds-decision\tsecond question\n')" \
    "closing one of two colon-form decisions"
  pass "two colon-form keyed decisions never collapse into one shared bucket"
}

test_mid_note_prose_mention_is_not_a_stated_key() {
  local dir
  dir=$(case_dir prose)
  # Only a token at the head of the note states a key; a summary merely
  # mentioning "[key=x]" deeper in must neither open nor close that key.
  printf 'needs-decision: pick a [key=red] or [key=blue] theme\n' > "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'default\tneeds-decision\tpick a [key=red] or [key=blue] theme\n')" \
    "mid-note prose mention"

  printf 'needs-decision [key=red]: which shade\n' >> "$dir/t.status"
  printf 'working: still thinking about [key=red] here\n' >> "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'default\tneeds-decision\tpick a [key=red] or [key=blue] theme\nred\tneeds-decision\twhich shade\n')" \
    "prose mention leaves the open set untouched"
  pass "a [key=x] mentioned mid-note is prose, never an opened or closed key"
}

test_malformed_stated_key_never_collapses_to_default() {
  local dir
  dir=$(case_dir malformed)
  # A stated-but-invalid slug is rejected in BOTH positions - identically,
  # and never rewritten into the shared default bucket.
  printf 'needs-decision [key=bad key]: before-colon malformed\n' > "$dir/before.status"
  printf 'needs-decision: [key=bad key] colon-first malformed\n' > "$dir/after.status"
  assert_fold "$dir/before.status" "" "malformed before-colon key"
  assert_fold "$dir/after.status" "" "malformed colon-first key"
  pass "a malformed stated key is rejected in both positions, never folded as default"
}

# A remote secondmate reply routinely prepends a "[corr=<hex>]" correlation
# tag ahead of "[key=...]" (issue: a remote reply's "needs-decision
# [corr=d448ea86afa4bf67] [key=x]: ..." folded to no open decision at all,
# because the verb parser only stripped a leading "[key=...]" token and left
# the corr tag glued onto the returned verb word). These cases drive the real
# status_line_verb directly, over every bracket-tag shape that precedes the
# colon, to pin the general fix: strip EVERY "[name=value]" tag there, not
# just "[key=...]", regardless of order or count.
test_status_line_verb_strips_every_bracket_tag_before_colon() {
  local v

  v=$(status_line_verb 'needs-decision [corr=d448ea86afa4bf67] [key=loan-installment-cadence-amount]: fill in the terms')
  [ "$v" = "needs-decision" ] || fail "corr-then-key tag order: got '$v'"

  v=$(status_line_verb 'needs-decision [key=loan-installment-cadence-amount] [corr=d448ea86afa4bf67]: fill in the terms')
  [ "$v" = "needs-decision" ] || fail "key-then-corr tag order: got '$v'"

  v=$(status_line_verb 'needs-decision [corr=d448ea86afa4bf67]: fill in the terms')
  [ "$v" = "needs-decision" ] || fail "corr-only tag: got '$v'"

  v=$(status_line_verb 'blocked [corr=aaaa1111bbbb2222] [key=creds]: waiting on the deploy token')
  [ "$v" = "blocked" ] || fail "blocked with corr+key: got '$v'"

  v=$(status_line_verb 'resolved [corr=aaaa1111bbbb2222] [key=creds]: answered: rotated')
  [ "$v" = "resolved" ] || fail "resolved with corr+key: got '$v'"

  pass "status_line_verb strips every bracket tag before the colon, in any order, and recovers the bare verb"
}

test_corr_and_key_tags_open_and_close_under_the_stated_key() {
  local dir expected
  dir=$(case_dir corr-and-key)
  printf 'needs-decision [corr=d448ea86afa4bf67] [key=loan-installment-cadence-amount]: pick the cadence\n' \
    > "$dir/t.status"
  expected=$(printf 'loan-installment-cadence-amount\tneeds-decision\tpick the cadence\n')
  assert_fold "$dir/t.status" "$expected" "corr-then-key opens under the stated key"

  printf 'resolved [corr=d448ea86afa4bf67] [key=loan-installment-cadence-amount]: answered: monthly\n' \
    >> "$dir/t.status"
  assert_fold "$dir/t.status" "" "corr-then-key resolution closes the same stated key"
  pass "a [corr=...] tag ahead of [key=...] no longer swallows the verb: opens and closes under the stated key"
}

test_corr_only_tag_opens_as_default_like_a_bare_line() {
  local dir bare corred
  dir=$(case_dir corr-only)
  printf 'needs-decision: which vendor\n' > "$dir/bare.status"
  printf 'needs-decision [corr=d448ea86afa4bf67]: which vendor\n' > "$dir/corred.status"

  bare=$(status_open_decisions "$dir/bare.status")
  corred=$(status_open_decisions "$dir/corred.status")
  [ "$corred" = "$bare" ] \
    || fail "a corr-only tag folded differently than the bare line: '$corred' vs '$bare'"
  assert_fold "$dir/corred.status" "$(printf 'default\tneeds-decision\twhich vendor\n')" "corr-only tag"
  pass "a [corr=...] tag with no stated key opens under 'default', exactly like a bare needs-decision line"
}

test_key_only_before_colon_still_opens_no_regression() {
  local dir
  dir=$(case_dir key-only-no-corr)
  printf 'needs-decision [key=loan-installment-cadence-amount]: pick the cadence\n' > "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'loan-installment-cadence-amount\tneeds-decision\tpick the cadence\n')" \
    "key-only before colon, no corr tag"
  pass "a [key=x] tag alone (no corr tag) still opens x - no regression from the tag-stripping fix"
}

test_blocked_and_resolved_are_tag_order_independent() {
  local dir
  dir=$(case_dir blocked-tag-order)
  printf 'blocked [corr=aaaa1111bbbb2222] [key=creds]: waiting on the deploy token\n' > "$dir/a.status"
  assert_fold "$dir/a.status" "$(printf 'creds\tblocked\twaiting on the deploy token\n')" \
    "blocked corr-then-key"

  printf 'blocked [key=creds] [corr=aaaa1111bbbb2222]: waiting on the deploy token\n' > "$dir/b.status"
  assert_fold "$dir/b.status" "$(printf 'creds\tblocked\twaiting on the deploy token\n')" \
    "blocked key-then-corr"

  printf 'blocked [corr=aaaa1111bbbb2222] [key=creds]: waiting on the deploy token\n' > "$dir/c.status"
  printf 'resolved [corr=aaaa1111bbbb2222] [key=creds]: answered: rotated\n' >> "$dir/c.status"
  assert_fold "$dir/c.status" "" "blocked/resolved corr+key close together regardless of tag order"
  pass "blocked/resolved parse their bare verb with any bracket-tag order preceding the colon"
}

test_incremental_agrees_with_full_fold_across_appends() {
  local dir f expected
  dir=$(case_dir incremental)
  f="$dir/t.status"
  # assert_fold already pins incremental==full per snapshot; this case pins the
  # agreement ACROSS appends, where the incremental path folds only the new
  # bytes on top of its persisted open set while the full fold re-reads
  # everything from scratch.
  printf 'needs-decision: [key=seam-max-bound] pick the bound\n' > "$f"
  expected=$(printf 'seam-max-bound\tneeds-decision\tpick the bound\n')
  assert_fold "$f" "$expected" "colon-first open, first read"

  printf 'working: routine progress note\n' >> "$f"
  printf 'needs-decision: [key=other] a second colon-form question\n' >> "$f"
  expected=$(printf 'seam-max-bound\tneeds-decision\tpick the bound\nother\tneeds-decision\ta second colon-form question\n')
  assert_fold "$f" "$expected" "colon-first opens buried under later appends"

  printf 'resolved [key=seam-max-bound]: answered: use 4\n' >> "$f"
  printf 'resolved: [key=other] cleared on its own\n' >> "$f"
  assert_fold "$f" "" "cross-position resolutions close both"
  pass "the incremental fold matches the full fold across appends in both key positions"
}

test_stated_key_is_honored_in_both_positions
test_bare_keyless_line_still_folds_to_default
test_resolution_closes_across_positions
test_blocked_is_position_tolerant_like_needs_decision
test_two_colon_form_decisions_stay_distinct
test_mid_note_prose_mention_is_not_a_stated_key
test_malformed_stated_key_never_collapses_to_default
test_status_line_verb_strips_every_bracket_tag_before_colon
test_corr_and_key_tags_open_and_close_under_the_stated_key
test_corr_only_tag_opens_as_default_like_a_bare_line
test_key_only_before_colon_still_opens_no_regression
test_blocked_and_resolved_are_tag_order_independent
test_incremental_agrees_with_full_fold_across_appends

# status_key_closing_verb reports HOW the status side currently reads one key,
# which is what lets a consumer tell a settled key from a key handed to a
# durable captain-held task. The two closing verbs must stay distinguishable:
# `resolved` claims the question is settled outright, while `captain-held` is
# the verified transfer to that task, so treating them alike would either lose
# the record-divergence signal or invent one on every correct transfer.
test_closing_verb_separates_resolution_from_durable_transfer() {
  local dir f
  dir=$(case_dir closing-verb)
  f="$dir/a.status"
  cat > "$f" <<'EOF'
working: started
needs-decision [key=route]: north or south
resolved [key=route]: answered: north
needs-decision [key=access]: open or restricted
captain-held [key=access]: tracked by sample-access-call
blocked [key=creds]: need the deploy token
done: everything else shipped
EOF
  [ "$(status_key_closing_verb "$f" route)" = resolved ] \
    || fail "a resolved key did not report the resolve verb: '$(status_key_closing_verb "$f" route)'"
  [ "$(status_key_closing_verb "$f" access)" = captain-held ] \
    || fail "a durable-transfer close reported the wrong verb: '$(status_key_closing_verb "$f" access)'"
  [ "$(status_key_closing_verb "$f" creds)" = blocked ] \
    || fail "a still-open key must report its opening verb: '$(status_key_closing_verb "$f" creds)'"
  [ -z "$(status_key_closing_verb "$f" never-mentioned)" ] \
    || fail "a key with no transition line reported a verb"
  [ -z "$(status_key_closing_verb "$dir/absent.status" route)" ] \
    || fail "an absent status file reported a verb"
  pass "status_key_closing_verb separates resolution, durable transfer, and still-open"
}

# The reported verb is the LAST transition, read through the same fold rule as
# everything else: the colon-first key position counts, a re-opened key reports
# open again, and a prose mention is never a transition.
test_closing_verb_tracks_the_last_transition_in_both_positions() {
  local dir f
  dir=$(case_dir closing-verb-last)
  f="$dir/a.status"
  cat > "$f" <<'EOF'
needs-decision: [key=route] colon-first open
resolved: [key=route] colon-first close
EOF
  [ "$(status_key_closing_verb "$f" route)" = resolved ] \
    || fail "a colon-first resolution was not seen: '$(status_key_closing_verb "$f" route)'"

  printf 'needs-decision [key=route]: re-opened after a bad answer\n' >> "$f"
  [ "$(status_key_closing_verb "$f" route)" = needs-decision ] \
    || fail "a re-opened key still reported closed: '$(status_key_closing_verb "$f" route)'"

  printf 'resolved [key=route]: answered: south after all\n' >> "$f"
  [ "$(status_key_closing_verb "$f" route)" = resolved ] \
    || fail "the last of several transitions was not reported: '$(status_key_closing_verb "$f" route)'"

  printf 'working: a later append that only mentions [key=route] as prose\n' >> "$f"
  [ "$(status_key_closing_verb "$f" route)" = resolved ] \
    || fail "a prose mention changed the reported verb: '$(status_key_closing_verb "$f" route)'"
  pass "status_key_closing_verb reports the last real transition, in either key position"
}

test_closing_verb_separates_resolution_from_durable_transfer
test_closing_verb_tracks_the_last_transition_in_both_positions

# The per-key read pre-selects candidate lines by their leading verb before the
# bash fold sees them, and the resolve/durable-transfer verbs are overridable, so
# an overridden verb buried behind unrelated history must still close its key.
test_closing_verb_honors_overridden_transition_verbs() {
  local dir f i
  dir=$(case_dir closing-verb-overrides)
  f="$dir/task.status"
  printf 'kind=ship\n' > "$dir/task.meta"
  printf 'blocked [key=route]: waiting\n' > "$f"
  for ((i = 0; i < 200; i++)); do
    printf 'note: routine reply\nworking: still going\nContinuation prose here.\n' >> "$f"
  done
  printf 'answered [key=route]: settled\n' >> "$f"
  [ "$(FM_CLASSIFY_RESOLVE_VERB=answered status_key_closing_verb "$f" route)" = answered ] \
    || fail "an overridden resolve verb stopped closing its key"
  [ "$(status_key_closing_verb "$f" route)" = blocked ] \
    || fail "without the override the same line must leave the key open"
  printf 'blocked [key=access]: waiting\nawaiting-captain [key=access]: handed off\n' >> "$f"
  [ "$(FM_CLASSIFY_CAPTAIN_HELD_VERB=awaiting-captain status_key_closing_verb "$f" access)" = awaiting-captain ] \
    || fail "an overridden durable-transfer verb stopped closing its key"
  pass "overridden resolve and durable-transfer verbs still close keys behind unrelated history"
}

test_closing_verb_filters_unrelated_history_without_subshell_growth() {
  local dir f want tag size i level small large
  dir=$(case_dir closing-verb-processes)
  f="$dir/task.status"
  printf 'kind=secondmate\n' > "$dir/task.meta"
  for want in route default; do
    tag="[key=$want]"
    [ "$want" != default ] || tag=''
    for size in 1 1000; do
      printf 'blocked corr=0123456789abcdef %s: waiting\n' "$tag" > "$f"
      for ((i = 0; i < size; i++)); do
        printf 'note: routine reply\nworking: mentions [key=%s] in prose\ndone: another task finished\nfailed: unrelated work\nPR ready https://example.com/pull/1\n\n' "$want" >> "$f"
        if [ "$want" != default ]; then
          printf 'blocked [key=other]: another question\nresolved [key=other]: answered\n' >> "$f"
        fi
      done
      printf 'resolved corr=0123456789abcdef: %s answered\nnote: cleanup complete\n' "$tag" >> "$f"
      : > "$dir/children-$size"
      (
        level=$BASH_SUBSHELL
        set -T
        trap 'if [ "$BASH_SUBSHELL" -gt "$level" ]; then printf x >> "$dir/children-$size"; fi' DEBUG
        status_key_closing_verb "$f" "$want" > "$dir/output"
      )
      [ "$(cat "$dir/output")" = resolved ] || fail "$want lost its resolution behind unrelated history"
    done
    small=$(wc -c < "$dir/children-1")
    large=$(wc -c < "$dir/children-1000")
    [ "$large" -le "$((small + 20))" ] || fail "$want launches subprocess work for unrelated history ($small -> $large)"
  done
  pass "per-key reads retain resolutions without subprocess work growing with unrelated history"
}

test_closing_verb_filter_preserves_terminal_chronology() {
  local dir f kind want tag terminal expected
  dir=$(case_dir closing-verb-terminals)
  f="$dir/task.status"
  for kind in ship scout secondmate; do
    printf 'kind=%s\n' "$kind" > "$dir/task.meta"
    for want in access default; do
      tag="[key=$want]"
      [ "$want" != default ] || tag=''
      for terminal in 'done' failed; do
        printf 'blocked %s: waiting\n' "$tag" > "$f"
        case "$terminal" in
          done) printf 'done: report saved\n' >> "$f" ;;
          failed) printf 'failed corr=0123456789abcdef [key=other]: task failed\n' >> "$f" ;;
        esac
        printf 'note: cleanup complete\n' >> "$f"
        expected=$terminal
        [ "$kind" != secondmate ] || expected=blocked
        [ "$(status_key_closing_verb "$f" "$want")" = "$expected" ] || fail "$kind/$want lost $terminal chronology"
        printf 'needs-decision: [key=%s] reopened\nnote: more cleanup\n' "$want" >> "$f"
        [ "$(status_key_closing_verb "$f" "$want")" = needs-decision ] || fail "$kind/$want lost a post-terminal reopening"
      done
    done
  done
  pass "per-key filtering retains ship/scout terminals, reopenings, and secondmate blockers"
}

test_closing_verb_filters_unrelated_history_without_subshell_growth
test_closing_verb_honors_overridden_transition_verbs
test_closing_verb_filter_preserves_terminal_chronology

test_bare_prose_cannot_impersonate_a_terminal_declaration() {
  local dir f kind word open
  dir=$(case_dir prose-terminal)
  open=$(printf 'route\tneeds-decision\tA or B?\n')
  for kind in ship scout; do
    for word in 'done' failed; do
      f="$dir/$kind-$word.status"
      printf 'kind=%s\n' "$kind" > "$dir/$kind-$word.meta"
      printf 'needs-decision [key=route]: A or B?\npaused: waiting on the vendor\nSteps remaining:\n %s\n' \
        "$word" > "$f"
      assert_fold "$f" "$open" "$kind: bare '$word' prose"
      [ "$(status_key_closing_verb "$f" route)" = needs-decision ] \
        || fail "$kind: bare '$word' prose closed a still-open key"
      f="$dir/$kind-$word-real.status"
      printf 'kind=%s\n' "$kind" > "$dir/$kind-$word-real.meta"
      printf 'needs-decision [key=route]: A or B?\n%s: real outcome\n' "$word" > "$f"
      assert_fold "$f" '' "$kind: genuine $word supersedes"
      [ "$(status_key_closing_verb "$f" route)" = "$word" ] \
        || fail "$kind: genuine $word no longer supersedes the open key"
    done
  done
  pass "prose without a colon cannot impersonate a ship or scout terminal declaration"
}

test_bare_prose_cannot_impersonate_a_terminal_declaration

test_bare_prose_cannot_open_or_close_a_decision() {
  local dir f word blocked
  dir=$(case_dir prose-decision)
  blocked=$(printf 'default\tblocked\tneed release access\n')
  for word in blocked needs-decision resolved; do
    f="$dir/open-$word.status"
    printf 'kind=ship\n' > "$dir/open-$word.meta"
    printf 'working: investigating the deploy\nOptions considered:\n %s\n' "$word" > "$f"
    assert_fold "$f" '' "bare '$word' prose opened a decision"

    f="$dir/close-$word.status"
    printf 'kind=ship\n' > "$dir/close-$word.meta"
    printf 'blocked: need release access\nSteps remaining:\n %s\n' "$word" > "$f"
    assert_fold "$f" "$blocked" "bare '$word' prose moved an open decision"
  done

  f="$dir/keyed-colonless.status"
  printf 'kind=ship\n' > "$dir/keyed-colonless.meta"
  printf 'blocked [key=access]\n' > "$f"
  assert_fold "$f" "$(printf 'access\tblocked\tblocked [key=access]\n')" \
    "a keyed colonless line stopped opening its key"
  printf 'resolved [key=access]\n' >> "$f"
  assert_fold "$f" '' "a keyed colonless line stopped closing its key"

  f="$dir/real-resolution.status"
  printf 'kind=ship\n' > "$dir/real-resolution.meta"
  printf 'blocked: need release access\nresolved: access granted\n' > "$f"
  assert_fold "$f" '' "a genuine resolution stopped closing its decision"
  pass "only a colon-bearing or keyed line is a decision transition in the fold"
}

# A stated [key=default] is the shared decision bucket --resolve-key default
# writes. It must keep closing a keyless decision, and it must not cancel a
# keyless live wait that only prints as default. A worker's own keyless
# resolved: still retracts that wait, and neither form closes a differently
# keyed wait.
test_keyless_wait_survives_stated_default_retraction() {
  local dir f
  dir=$(case_dir keyless-wait)
  f="$dir/live.status"
  printf 'needs-decision: which color\n' > "$f"
  printf 'paused: waiting on the vendor release\n' >> "$f"
  assert_fold "$f" "$(printf 'default\tneeds-decision\twhich color\n')" \
    "keyless decision stays open beside the wait"
  [ "$(status_open_activities "$f")" = "$(printf 'default\tpaused\twaiting on the vendor release\n')" ] \
    || fail "keyless pause did not open as its own default phase: '$(status_open_activities "$f")'"

  printf 'resolved [key=default]: answered: blue\n' >> "$f"
  assert_fold "$f" "" "stated default retraction closes the keyless decision"
  [ "$(status_open_activities "$f")" = "$(printf 'default\tpaused\twaiting on the vendor release\n')" ] \
    || fail "stated default retraction cancelled the unrelated keyless wait: '$(status_open_activities "$f")'"

  printf 'paused: waiting on the vendor release\nresolved: [key=default] answered: blue\n' \
    > "$dir/colon-first.status"
  [ "$(status_open_activities "$dir/colon-first.status")" = "$(printf 'default\tpaused\twaiting on the vendor release\n')" ] \
    || fail "a colon-first stated default retraction cancelled the keyless wait: '$(status_open_activities "$dir/colon-first.status")'"

  printf 'paused: waiting on the vendor release\n' > "$dir/self.status"
  printf 'resolved: the vendor shipped\n' >> "$dir/self.status"
  [ -z "$(status_open_activities "$dir/self.status")" ] \
    || fail "a keyless self-retraction left the keyless wait open: '$(status_open_activities "$dir/self.status")'"

  printf 'paused [key=legal]: awaiting counsel\n' > "$dir/keyed.status"
  printf 'resolved [key=default]: answered: blue\n' >> "$dir/keyed.status"
  printf 'resolved: unrelated keyless close\n' >> "$dir/keyed.status"
  [ "$(status_open_activities "$dir/keyed.status")" = "$(printf 'legal\tpaused\tawaiting counsel\n')" ] \
    || fail "a default or keyless retraction closed a keyed wait: '$(status_open_activities "$dir/keyed.status")'"

  printf 'paused [key=default]: named default wait\n' > "$dir/stated.status"
  printf 'resolved [key=default]: that wait cleared\n' >> "$dir/stated.status"
  [ -z "$(status_open_activities "$dir/stated.status")" ] \
    || fail "a stated default retraction did not close the stated default wait"

  printf 'working: legacy start\ndone: legacy completion\n' > "$dir/legacy.status"
  [ -z "$(status_open_activities "$dir/legacy.status")" ] \
    || fail "a keyless terminal stopped superseding the keyless working phase"

  printf 'paused: waiting on the vendor release\nneeds-decision [key=default]: which color\n' \
    > "$dir/stated-open.status"
  [ "$(status_open_activities "$dir/stated-open.status")" = "$(printf 'default\tpaused\twaiting on the vendor release\n')" ] \
    || fail "a stated default decision cancelled the keyless wait: '$(status_open_activities "$dir/stated-open.status")'"
  pass "a stated default retraction closes its decision and leaves an unrelated keyless wait standing"
}

# The supervisors' declared-wait read keeps a pause standing behind answers
# for other keys even when those answers outrun the bounded tail window, and a
# resolved line for the pause's own key still retracts it from there.
test_declared_wait_survives_answers_past_the_event_window() {
  local dir f i
  dir=$(case_dir declared-wait-window)
  f="$dir/answered.status"
  printf 'needs-decision: which color\npaused: waiting on the vendor release\n' > "$f"
  i=0
  while [ "$i" -le "$FM_CLASSIFY_EVENT_WINDOW_LINES" ]; do
    printf 'resolved [key=q%s]: answered\n' "$i" >> "$f"
    i=$((i + 1))
  done
  printf 'resolved [key=default]: answered: blue\n' >> "$f"
  [ "$(status_declared_wait_line "$f")" = 'paused: waiting on the vendor release' ] \
    || fail "answers past the event window cancelled the wait: '$(status_declared_wait_line "$f")'"
  printf 'resolved: the vendor shipped\n' >> "$f"
  [ -z "$(status_declared_wait_line "$f")" ] \
    || fail "the worker's own keyless resolved line did not retract the wait past the window"
  pass "a declared wait outlives answers for other keys beyond the event window, and its own resolved line retracts it"
}

test_keyless_wait_survives_stated_default_retraction
test_declared_wait_survives_answers_past_the_event_window
test_bare_prose_cannot_open_or_close_a_decision

# status_event_recorded is an idempotent retry check: a stamped retry matches,
# and no later resolved line - for another key, outside the reserved-key
# vocabulary, or the real close of that key - makes a recorded line new again.
# The same holds for a note and a done line.
test_recorded_line_stays_recorded_across_a_resolve() {
  local dir f line
  dir=$(case_dir episode)
  f="$dir/task.status"
  line='blocked [key=pending-reply-abc]: pending-reply-delivery-unknown: task=mate pending-reply-id=abc request=wake'
  printf '%s\n' "$line" > "$f"
  status_event_recorded "$f" "$line" \
    || fail "the open blocker was not recorded"
  status_event_recorded "$f" \
    "blocked [key=pending-reply-abc] [at=1700000000]: pending-reply-delivery-unknown: task=mate pending-reply-id=abc request=wake" \
    || fail "a stamp made the recorded blocker look new"
  printf '%s\n' 'resolved [key=other]: answered elsewhere' >> "$f"
  status_event_recorded "$f" "$line" \
    || fail "another key's resolve made the blocker look new"
  printf '%s\n' 'resolved [key=pending-reply-abc]: answered: not this library' >> "$f"
  status_event_recorded "$f" "$line" \
    || fail "a reserved-key resolve outside the vocabulary made the blocker look new"
  printf '%s\n' 'resolved [key=pending-reply-abc] [at=1700000001]: pending-reply-resolved: task=mate pending-reply-id=abc via=operator-resolve-key dismiss' >> "$f"
  [ -z "$(status_open_decisions "$f")" ] \
    || fail "the resolve did not close the decision: $(status_open_decisions "$f")"
  status_event_recorded "$f" "$line" \
    || fail "the resolve of its own key made the blocker look new"
  printf '%s\n' 'note: remote document did not transfer for ios: data/reply/missing.md - absent' \
    > "$dir/note.status"
  printf '%s\n' 'resolved: closed the default decision' >> "$dir/note.status"
  status_event_recorded "$dir/note.status" \
    'note: remote document did not transfer for ios: data/reply/missing.md - absent' \
    || fail "a resolve made a note look new"
  printf '%s\n' 'done [corr=abcd]: shipped' > "$dir/done.status"
  printf '%s\n' 'resolved [key=default]: closed' >> "$dir/done.status"
  status_event_recorded "$dir/done.status" 'done [corr=abcd]: shipped' \
    || fail "a resolve made a done line look new"
  pass "a recorded line stays recorded across a later resolve"
}

test_recorded_line_stays_recorded_across_a_resolve

test_dated_decisions_ignore_rejected_openers() {
  local dir f expected
  dir=$(case_dir dated-rejected-openers)
  f="$dir/pending.status"
  printf 'kind=secondmate\n' > "$dir/pending.meta"
  printf 'needs-decision [key=pending-reply-route] [at=100]: pending-reply-missed: choose a recovery route\n' > "$f"
  printf 'needs-decision [key=pending-reply-route] [at=200]: unrelated prose using the reserved key\n' >> "$f"
  expected=$(printf 'pending-reply-route\tneeds-decision\tpending-reply-missed: choose a recovery route\n')
  assert_fold "$f" "$expected" "unrelated reserved-key declaration"
  assert_equals "$(printf 'pending-reply-route\tneeds-decision\t100\tpending-reply-missed: choose a recovery route\n')" \
    "$(status_open_decisions_dated "$f")" "a rejected reserved-key declaration refreshed the opening date"

  printf 'needs-decision [key=pending-reply-route] [at=300]: pending-reply-delivery-unknown: choose a recovery route\n' >> "$f"
  assert_equals "$(printf 'pending-reply-route\tneeds-decision\t300\tpending-reply-delivery-unknown: choose a recovery route\n')" \
    "$(status_open_decisions_dated "$f")" "an accepted reserved-key declaration did not refresh the opening date"

  f="$dir/default.status"
  printf 'blocked [at=100]: need release access\nblocked [at=200]\n' > "$f"
  assert_fold "$f" "$(printf 'default\tblocked\tneed release access\n')" "bare stamped continuation"
  assert_equals "$(printf 'default\tblocked\t100\tneed release access\n')" \
    "$(status_open_decisions_dated "$f")" "a bare stamped continuation erased the accepted opening date"
  pass "dated decisions use only openings accepted by the declaration and reserved-key fold guards"
}

test_dated_decisions_follow_valid_reopenings() {
  local dir f
  dir=$(case_dir dated-reopenings)
  f="$dir/task.status"
  printf 'kind=ship\n' > "$dir/task.meta"
  printf 'needs-decision [key=route] [at=100]: north or south\n' > "$f"
  assert_equals "$(printf 'route\tneeds-decision\t100\tnorth or south\n')" \
    "$(status_open_decisions_dated "$f")" "an ordinary opening lost its timestamp"
  printf 'resolved [key=route] [at=200]: north\n' >> "$f"
  assert_equals "" "$(status_open_decisions_dated "$f")" "a resolved key retained an opening date"
  printf 'blocked [key=route] [at=300]: north is closed\n' >> "$f"
  assert_equals "$(printf 'route\tblocked\t300\tnorth is closed\n')" \
    "$(status_open_decisions_dated "$f")" "a valid reopening kept the resolved opening date"
  printf 'done [at=400]: landed\n' >> "$f"
  assert_equals "" "$(status_open_decisions_dated "$f")" "a ship terminal retained an opening date"
  printf 'needs-decision [at=500]: [key=route] choose another route\n' >> "$f"
  assert_equals "$(printf 'route\tneeds-decision\t500\tchoose another route\n')" \
    "$(status_open_decisions_dated "$f")" "a colon-first post-terminal reopening lost its opening date"
  printf 'needs-decision [key=route] [at=600]: choose another route\n' >> "$f"
  assert_equals "$(printf 'route\tneeds-decision\t600\tchoose another route\n')" \
    "$(status_open_decisions_dated "$f")" "an accepted identical declaration did not refresh its opening date"
  printf 'needs-decision [key=route]: choose another route\n' >> "$f"
  assert_equals "$(printf 'route\tneeds-decision\t\tchoose another route\n')" \
    "$(status_open_decisions_dated "$f")" "an accepted unstamped reopening inherited an earlier date"
  pass "dated decisions retain only the last valid reopening across resolutions and terminal declarations"
}

test_identified_decisions_keep_the_surviving_opening() {
  local dir f original identified
  dir=$(case_dir identified-openings)
  f="$dir/task.status"
  printf 'kind=ship\n' > "$dir/task.meta"
  printf 'needs-decision [key=route]: inner\ttab kept\n' > "$f"
  original=$(printf 'route\tneeds-decision\t\tinner\ttab kept')
  identified=$(printf 'route\tneeds-decision\t\t0\tinner\ttab kept')
  assert_equals "$original" "$(status_open_decisions_dated "$f")" "the default dated API changed"
  assert_equals "$identified" "$(status_open_decisions_dated "$f" '' --with-opening)" "the first opener lost its identity"
  printf 'working: unrelated progress\nnote: mentions needs-decision in prose\n' >> "$f"
  assert_equals "$identified" "$(status_open_decisions_dated "$f" '' --with-opening)" "unrelated appends changed the opener"
  assert_equals "$identified" "$(status_open_decisions_dated "$f" '' --with-opening)" "a no-op read changed the opener"
  printf 'resolved [key=route]: answered\nneeds-decision [key=route]: inner\ttab kept\n' >> "$f"
  assert_equals "$original" "$(status_open_decisions_dated "$f")" "unstamped compatibility changed"
  assert_equals "$(printf 'route\tneeds-decision\t\t2\tinner\ttab kept')" \
    "$(status_open_decisions_dated "$f" '' --with-opening)" "byte-identical reopenings shared an identity"
  printf 'done: first deliverable complete\nneeds-decision [key=route] [at=100]: same second\n' >> "$f"
  assert_equals "$(printf 'route\tneeds-decision\t100\t4\tsame second')" \
    "$(status_open_decisions_dated "$f" '' --with-opening)" "a post-terminal opener lost its identity"
  printf 'resolved [key=route] [at=100]: answered\nneeds-decision [key=route] [at=100]: same second\n' >> "$f"
  assert_equals "$(printf 'route\tneeds-decision\t100\t6\tsame second')" \
    "$(status_open_decisions_dated "$f" '' --with-opening)" "equal timestamps hid a new opening"
  f="$dir/custom.status"
  printf 'needs-decision [key=route]: first opening\nanswered [key=route]: custom resolution\nneeds-decision [key=route]: another opening\n' > "$f"
  assert_equals "$(printf 'route\tneeds-decision\t\t2\tanother opening')" \
    "$(FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions_dated "$f" '' --with-opening)" \
    "the identified fold ignored the configured resolution verb"
  pass "optional opening identity distinguishes unstamped and same-clock recurrence without changing dated compatibility"
}

test_identified_decisions_keep_the_surviving_opening

test_actual_stream_identity_preserves_raw_fold_semantics() {
  local dir f stream expected
  dir=$(case_dir actual-stream-raw-filter);f="$dir/task.status"
  printf 'needs-decision [key=gate]: unresolved\tinner tab\nresol\000ved [key=gate]: malformed\n' > "$f"
  stream=$(perl -e 'my @s=stat($ARGV[0]); print "$s[0]:$s[1]"' "$f")
  expected=$(printf 'gate\tneeds-decision\t\tunresolved\tinner tab')
  assert_equals "$expected" "$(status_open_decisions_dated "$f")" "malformed raw bytes became a default resolution"
  assert_equals "$(printf 'gate\tneeds-decision\t\t0\tunresolved\tinner tab')" \
    "$(status_open_decisions_dated "$f" '' --with-opening)" "ordinal mode changed the canonical raw filter"
  assert_equals "$(printf 'gate\tneeds-decision\t\t0\t%s\tunresolved\tinner tab' "$stream")" \
    "$(status_open_decisions_dated "$f" '' --with-identity)" "actual identity mode normalized raw bytes before filtering"
  pass "actual stream identity preserves default raw filtering, unknown age and inner-tab summaries"
}

test_actual_stream_identity_preserves_raw_fold_semantics

test_dated_decisions_close_only_the_exact_key_record() {
  local dir f expected
  dir=$(case_dir dated-exact-key)
  f="$dir/task.status"
  printf '%s\n' \
    'needs-decision [key=first] [at=100]: mentions [key=a.b], tabs aside, and .* regex prose' \
    'needs-decision [key=axb] [at=110]: keep this different key' \
    'blocked [key=a.b] [at=120]: credentials [x] (y) * remain literal' \
    'needs-decision [key=last] [at=130]: final question' \
    'resolved [key=a.b] [at=140]: credentials arrived' > "$f"
  expected=$(printf '%s\n' \
    $'first\tneeds-decision\t100\tmentions [key=a.b], tabs aside, and .* regex prose' \
    $'axb\tneeds-decision\t110\tkeep this different key' \
    $'last\tneeds-decision\t130\tfinal question')
  assert_equals "$expected" "$(status_open_decisions_dated "$f")" \
    "closing a dotted middle key removed a different key or interpreted note prose"
  printf 'resolved [key=first]: answered\nresolved [key=last]: answered\n' >> "$f"
  assert_fold "$f" $'axb\tneeds-decision\tkeep this different key' "closing first and last keys"
  assert_equals $'axb\tneeds-decision\t110\tkeep this different key' \
    "$(status_open_decisions_dated "$f")" "closing neighboring keys changed the surviving age"
  pass "dated and ordinary folds close only exact keys at every record position"
}

test_dated_decisions_close_only_the_exact_key_record

# A byte cap can cut a multibyte character, so a recorded note can hold a byte
# run that is not valid UTF-8. Under a UTF-8 locale such a line must fold like
# any other: its key still closes, its neighbors still close, and a reserved
# key still reads its note. The case runs in a subshell so the locale it forces
# cannot leak into another case. No fixture line ends inside an incomplete
# multibyte character: bash 5's `read` under a UTF-8 locale takes the newline
# that follows into that character and joins the next line, on main as here,
# before any reader sees either line.
test_invalid_utf8_note_folds_like_any_other_line() {
  local dir f utf8 probe=$'\xc3\xa9'
  dir=$(case_dir invalid-utf8-note)
  f="$dir/lane.status"
  printf 'kind=secondmate\n' > "$dir/lane.meta"
  utf8=$(locale -a 2>/dev/null | grep -i -E '^(C|en_US)\.utf-?8$' | head -1)
  [ -n "$utf8" ] || fail "no UTF-8 locale is installed to fold an invalid byte under"
  (
    LC_ALL=$utf8
    [ "${#probe}" = 1 ] || fail "locale $utf8 did not read a two-byte character as one"
    printf 'needs-decision [key=a] [at=100]: bad \xff byte\n' > "$f"
    assert_fold "$f" "$(printf 'a\tneeds-decision\tbad \xff byte')" "an open note holding an invalid byte"
    assert_equals "$(printf 'a\tneeds-decision\t100\tbad \xff byte')" "$(status_open_decisions_dated "$f")" \
      "an invalid byte in the note cost the opening its key, date, or summary"
    printf 'resolved [key=a]: done\n' >> "$f"
    assert_fold "$f" "" "a resolved line after an invalid-byte note"
    assert_equals "" "$(status_open_decisions_dated "$f")" "an invalid-byte note stayed open and dated after its resolve"
    assert_equals "resolved" "$(status_key_closing_verb "$f" a)" "an invalid-byte note hid its key's closing verb"

    {
      printf 'needs-decision [key=a] [at=100]: bad \xff byte\n'
      printf 'needs-decision [key=b]: clean question\n'
      printf 'resolved [key=b]: answered\n'
      printf 'needs-decision [key=c] [at=10:30]: trunc \xe2\x80 cut\n'
      printf 'resolved [key=c]: done\n'
      printf 'resolved [key=a]: done\n'
      printf 'needs-decision [key=pending-reply-x1]: pending-reply-missed: caf\xe9 cut\n'
      printf 'blocked \xff[key=d] [at=200]: [key=e] a bad byte in the verb opens nothing\n'
      printf 'needs-decision: \xff [key=f] not a stated key\n'
    } > "$f"
    assert_fold "$f" "$(printf '%s\n' \
      "$(printf 'pending-reply-x1\tneeds-decision\tpending-reply-missed: caf\xe9 cut')" \
      "$(printf 'default\tneeds-decision\t\xff [key=f] not a stated key')")" \
      "invalid bytes across notes, a stamp, a reserved key, and a head"
    assert_equals "$(printf '%s\n' \
      "$(printf 'pending-reply-x1\tneeds-decision\t\tpending-reply-missed: caf\xe9 cut')" \
      "$(printf 'default\tneeds-decision\t\t\xff [key=f] not a stated key')")" \
      "$(status_open_decisions_dated "$f")" "the dated fold disagreed with the ordinary fold on invalid bytes"
    assert_equals $'blocked \xff' "$(status_line_verb $'blocked \xff[key=d] [at=200]: x')" \
      "an invalid byte before the colon changed the verb text"
  ) || exit 1
  pass "status lines holding invalid UTF-8 bytes fold, close, and date like any other line under $utf8"
}

test_invalid_utf8_note_folds_like_any_other_line

test_dated_decisions_ignore_rejected_openers
test_dated_decisions_follow_valid_reopenings
test_dated_decisions_pair_each_open_key_with_its_own_last_opening() {
  local dir f expected
  dir=$(case_dir dated-many-keys)
  f="$dir/lane.status"
  printf 'kind=secondmate\n' > "$dir/lane.meta"
  {
    printf 'needs-decision [key=alpha] [at=100]: first alpha question\n'
    printf 'blocked [key=beta] [at=110]: beta waits on a credential\n'
    printf 'note [at=120]: mentions [key=alpha] and [key=beta] in prose only\n'
    printf 'needs-decision [key=alpha] [at=130]: second alpha question\n'
    printf 'blocked [key=alpha] [at=140]: alpha is now a blocker\n'
    printf 'needs-decision [key=gamma] [at=150]: gamma question\n'
    printf 'resolved [key=gamma] [at=160]: gamma answered\n'
    printf 'needs-decision [at=170]: keyless question\n'
    printf 'needs-decision [key=beta]: unstamped beta reopening\n'
    printf 'blocked [key=beta] [at=190]: beta blocker again\n'
  } >> "$f"
  expected=$(printf '%s\n' \
    "$(printf 'alpha\tblocked\t140\talpha is now a blocker')" \
    "$(printf 'default\tneeds-decision\t170\tkeyless question')" \
    "$(printf 'beta\tblocked\t190\tbeta blocker again')")
  assert_equals "$expected" "$(status_open_decisions_dated "$f")" \
    "each open key took its own last opening, by verb"
  pass "dated decisions pair every open key with its own last opening in one log"
}

# A lane status log of current size (about 1.2k lines, a few hundred historical
# openings, 25 still open) must date every open decision in one pass over the
# log rather than rescanning the log per open key or forking per line. Compare
# external tool invocations at 5 vs 25 open keys over identical 1200-line logs.
test_dated_decisions_cost_does_not_scale_with_open_keys_times_lines() {
  local dir fakebin log f5 f25 f25w out5 out25 out25w calls5 calls25 grep25 script25 steps5 steps25 bytes25 bytes25w expected_count=25
  dir=$(case_dir dated-cost-bound)
  fakebin=$(fm_fakebin "$dir/fakebin")
  log="$dir/exec.log"
  fm_stub_cmds "$fakebin" "$log" passthrough perl python3 grep cat dd stat awk sed head tail wc date tr cut
  f5="$dir/lane5.status"; f25="$dir/lane25.status"; f25w="$dir/lane25w.status"
  printf 'kind=secondmate\n' > "$dir/lane5.meta"
  printf 'kind=secondmate\n' > "$dir/lane25.meta"
  printf 'kind=secondmate\n' > "$dir/lane25w.meta"
  awk 'BEGIN {
    n = 0
    for (i = 1; i <= 1200; i++) {
      r = i % 4
      if (r == 1) { n++; printf "needs-decision [key=lane-q%03d] [at=%d]: question %d\n", n, 1700000000 + i, n }
      else if (r == 2 && n > 5) printf "resolved [key=lane-q%03d] [at=%d]: answered %d\n", n, 1700000000 + i, n
      else printf "working [at=%d]: routine progress line %d with padding text for a realistic width\n", 1700000000 + i, i
    }
  }' > "$f5"
  FM_OUT25=$f25 FM_OUT25W=$f25w awk 'BEGIN {
    n = 0; pad = sprintf("%400s", ""); gsub(/ /, "x", pad)
    for (i = 1; i <= 1200; i++) {
      r = i % 4
      if (r == 1) {
        n++
        printf "needs-decision [key=lane-q%03d] [at=%d]: question %d\n", n, 1700000000 + i, n > ENVIRON["FM_OUT25"]
        if (n <= 25) printf "needs-decision [key=lane-q%03d] [at=%d]: question %d %s\n", n, 1700000000 + i, n, pad > ENVIRON["FM_OUT25W"]
        else printf "needs-decision [key=lane-q%03d] [at=%d]: question %d\n", n, 1700000000 + i, n > ENVIRON["FM_OUT25W"]
      } else if (r == 2 && n > 25) {
        printf "resolved [key=lane-q%03d] [at=%d]: answered %d\n", n, 1700000000 + i, n > ENVIRON["FM_OUT25"]
        printf "resolved [key=lane-q%03d] [at=%d]: answered %d\n", n, 1700000000 + i, n > ENVIRON["FM_OUT25W"]
      } else {
        printf "working [at=%d]: routine progress line %d with padding text for a realistic width\n", 1700000000 + i, i > ENVIRON["FM_OUT25"]
        printf "working [at=%d]: routine progress line %d with padding text for a realistic width\n", 1700000000 + i, i > ENVIRON["FM_OUT25W"]
      }
    }
  }'
  : > "$log"
  out5=$(PATH="$fakebin:$PATH" status_open_decisions_dated "$f5") || fail "5-open dated fold exited nonzero"
  calls5=$(wc -l < "$log" | tr -d ' ')
  : > "$log"
  out25=$(PATH="$fakebin:$PATH" status_open_decisions_dated "$f25") || fail "25-open dated fold exited nonzero"
  calls25=$(wc -l < "$log" | tr -d ' ')
  grep25=$(grep -c '^grep$' "$log" || true)
  script25=$(grep -cE '^(awk|python3|sed)$' "$log" || true)
  out25w=$(status_open_decisions_dated "$f25w") || fail "wide-summary dated fold exited nonzero"
  fm_trace_run "$dir/trace5" '+XT ' status_open_decisions_dated "$f5" || fail "5-open dated trace exited nonzero"
  fm_trace_run "$dir/trace25" '+XT ' status_open_decisions_dated "$f25" || fail "25-open dated trace exited nonzero"
  fm_trace_run "$dir/trace25w" '+XT ' status_open_decisions_dated "$f25w" || fail "wide-summary dated trace exited nonzero"
  steps5=$(grep -cE '^\++XT' "$dir/trace5" || true)
  steps25=$(grep -cE '^\++XT' "$dir/trace25" || true)
  bytes25=$(fm_trace_bytes "$dir/trace25")
  bytes25w=$(fm_trace_bytes "$dir/trace25w")
  assert_equals 5 "$(printf '%s\n' "$out5" | grep -c .)" "the 5-open fixture did not leave 5 decisions open"
  assert_equals "$expected_count" "$(printf '%s\n' "$out25" | grep -c .)" "the fixture did not leave 25 decisions open"
  assert_equals "$expected_count" "$(printf '%s\n' "$out25w" | grep -c .)" "the wide-summary fixture did not leave 25 decisions open"
  assert_equals "$(printf 'lane-q001\tneeds-decision\t1700000001\tquestion 1')" "$(printf '%s\n' "$out25" | head -1)" \
    "the first open decision lost its opening time"
  assert_equals "$(printf 'lane-q025\tneeds-decision\t1700000097\tquestion 25')" "$(printf '%s\n' "$out25" | tail -1)" \
    "the last open decision lost its opening time"
  [ "$calls25" -eq "$calls5" ] && [ "$calls25" -le 4 ] && [ "$grep25" -le 1 ] && [ "$script25" -eq 0 ] \
    || fail "dating 25 open decisions used $calls25 external calls (5-open=$calls5, grep=$grep25, scripts=$script25); expected constant single-pass work"
  [ "$steps5" -ge 1000 ] && [ $((steps25 * 10)) -le $((steps5 * 12)) ] \
    || fail "dating 25 open decisions took $steps25 shell steps vs $steps5 for 5 open; a per-key rescan of the log grows with the open set"
  [ "$bytes25" -gt 0 ] && [ $((bytes25w * 10)) -le $((bytes25 * 12)) ] \
    || fail "adding 10KB of open summaries grew traced shell bytes from $bytes25 to $bytes25w; retained summaries were carried across later transitions"
  pass "dating 25 open decisions over a 1200-line log uses constant single-pass work ($calls25 calls, 0 scripts, bounded trace bytes)"
}

test_dated_decisions_pair_each_open_key_with_its_own_last_opening
test_dated_decisions_cost_does_not_scale_with_open_keys_times_lines

# The dated output is tab-separated, so a note that ends in tabs must not carry
# them into the summary field: a consumer that splits on tabs would read an
# extra empty field. The ordinary fold keeps the note's own bytes.
test_dated_summary_never_ends_in_a_tab() {
  local dir f
  dir=$(case_dir dated-trailing-tab)
  f="$dir/task.status"
  printf 'needs-decision [key=tabbed] [at=100]: inner\ttab kept\t\t\n' > "$f"
  printf 'blocked [key=tagged] [at=110]: [key=other]\t\n' >> "$f"
  printf 'needs-decision [key=cut] [at=120]: bad \xff byte\t\n' >> "$f"
  assert_equals "$(printf '%s\n' \
    "$(printf 'tabbed\tneeds-decision\t100\tinner\ttab kept')" \
    "$(printf 'tagged\tblocked\t110\t[key=other]')" \
    "$(printf 'cut\tneeds-decision\t120\tbad \xff byte')")" \
    "$(status_open_decisions_dated "$f")" "a note ending in a tab left that tab on the dated summary"
  pass "a dated summary keeps inner tabs and never ends in one"
}

# Every transition drops its key from the open set, so the ordinary fold must
# maintain wide multibyte open sets (including raw non-UTF-8 bytes) bytewise and
# locale-independently with constant external process work across 400 churn
# transitions. Each run is a subshell so the locale it forces cannot leak.
test_fold_cost_does_not_scale_with_multibyte_open_set_width() {
  local dir fakebin log f fnarrow fmb utf8 probe=$'\xc3\xa9' pad i j calls_c calls_u scripts_u steps_narrow steps_wide
  dir=$(case_dir fold-multibyte-set-cost)
  fakebin=$(fm_fakebin "$dir/fakebin")
  log="$dir/exec.log"
  fm_stub_cmds "$fakebin" "$log" passthrough perl python3 grep cat dd stat awk sed head tail wc tr cut
  f="$dir/lane.status"; fnarrow="$dir/narrow.status"; fmb="$dir/mb.status"
  printf 'kind=secondmate\n' > "$dir/lane.meta"
  printf 'kind=secondmate\n' > "$dir/narrow.meta"
  printf 'kind=secondmate\n' > "$dir/mb.meta"
  utf8=$(locale -a 2>/dev/null | grep -i -E '^(C|en_US)\.utf-?8$' | head -1)
  [ -n "$utf8" ] || fail "no UTF-8 locale is installed to fold a multibyte open set under"
  awk 'BEGIN {
    pad = sprintf("%500s", ""); gsub(/ /, "\303\251", pad)
    for (i = 1; i <= 39; i++) printf "needs-decision [key=wide-q%02d] [at=%d]: question %d %s\n", i, 1700000000 + i, i, pad
    printf "needs-decision [key=wide-q40] [at=1700000040]: question 40 raw-\377\376-bytes %s\n", pad
    for (i = 1; i <= 200; i++) {
      printf "needs-decision [key=churn] [at=%d]: short question %d\n", 1700001000 + i, i
      printf "resolved [key=churn] [at=%d]: answered %d\n", 1700001000 + i, i
    }
  }' > "$f"
  awk 'BEGIN {
    pad = sprintf("%500s", ""); gsub(/ /, "\303\251", pad)
    for (i = 1; i <= 4; i++) printf "needs-decision [key=wide-q%02d] [at=%d]: question %d %s\n", i, 1700000000 + i, i, pad
    for (i = 1; i <= 200; i++) {
      printf "needs-decision [key=churn] [at=%d]: short question %d\n", 1700001000 + i, i
      printf "resolved [key=churn] [at=%d]: answered %d\n", 1700001000 + i, i
    }
  }' > "$fnarrow"
  awk 'BEGIN {
    pad = sprintf("%100s", ""); gsub(/ /, "\303\251", pad)
    for (i = 1; i <= 19; i++) printf "needs-decision [key=wide-q%02d] [at=%d]: question %d %s\n", i, 1700000000 + i, i, pad
    printf "needs-decision [key=wide-q20] [at=1700000020]: question 20 raw-\377\376-bytes %s\n", pad
    for (i = 1; i <= 20; i++) {
      printf "needs-decision [key=churn] [at=%d]: short question %d\n", 1700001000 + i, i
      printf "resolved [key=churn] [at=%d]: answered %d\n", 1700001000 + i, i
    }
  }' > "$fmb"
  pad=
  for ((j = 0; j < 500; j++)); do pad="$pad"$'\303\251'; done
  for ((i = 1; i <= 39; i++)); do
    printf 'wide-q%02d\tneeds-decision\tquestion %d %s\n' "$i" "$i" "$pad"
  done > "$dir/expected"
  printf 'wide-q40\tneeds-decision\tquestion 40 raw-\377\376-bytes %s' "$pad" >> "$dir/expected"
  : > "$log"
  ( LC_ALL=C PATH="$fakebin:$PATH" status_open_decisions "$f" > "$dir/out_c" ) || exit 1
  calls_c=$(wc -l < "$log" | tr -d ' ')
  : > "$log"
  (
    LC_ALL=$utf8
    [ "${#probe}" = 1 ] || fail "locale $utf8 did not read a two-byte character as one"
    PATH="$fakebin:$PATH" status_open_decisions "$f" > "$dir/out_u"
  ) || exit 1
  calls_u=$(wc -l < "$log" | tr -d ' ')
  scripts_u=$(grep -cE '^(awk|python3|sed)$' "$log" || true)
  cmp -s "$dir/expected" "$dir/out_c" || fail "folding 400 transitions over a wide multibyte open set changed the open records under C"
  cmp -s "$dir/expected" "$dir/out_u" || fail "folding 400 transitions over a wide multibyte open set changed the open records under $utf8"
  [ "$calls_u" -eq "$calls_c" ] && [ "$calls_u" -le 4 ] && [ "$scripts_u" -eq 0 ] \
    || fail "folding 400 transitions used $calls_u external calls ($scripts_u scripts) under $utf8 and $calls_c under C; expected constant single-pass work"
  ( LC_ALL=C; fm_trace_run "$dir/trace_narrow" '+XT ' status_open_decisions "$fnarrow" ) || fail "narrow fold trace exited nonzero"
  ( LC_ALL=C; fm_trace_run "$dir/trace_wide" '+XT ' status_open_decisions "$f" ) || fail "wide fold trace exited nonzero"
  steps_narrow=$(grep -cE '^\++XT' "$dir/trace_narrow" || true)
  steps_wide=$(grep -cE '^\++XT' "$dir/trace_wide" || true)
  [ "$steps_narrow" -gt 0 ] && [ $((steps_wide * 100)) -le $((steps_narrow * 115)) ] \
    || fail "folding over 40 wide open decisions took $steps_wide shell steps vs $steps_narrow for 4; every transition walks the open set"
  fm_assert_utf8_fold_bytewise "$dir/trace_utf8" "$utf8" "$fmb" "wide-q01" "wide-q20" || fail "UTF-8 bytewise fold trace failed"
  pass "folding 400 transitions over a wide multibyte open set is byte-identical and bytewise under $utf8 and C ($calls_u calls)"
}

test_spec_conflict_lifecycle() {
  local dir f open
  dir=$(mktemp -d "$TMP_ROOT/spec-conflict.XXXXXX")
  f="$dir/t1.status"
  printf 'kind=ship\nmode=direct-PR\nyolo=off\n' > "$dir/t1.meta"

  # 1. spec-conflict with concrete input-trace payload opens a blocking key.
  printf 'spec-conflict [at=1700000100] [key=c1]: input={a:1,b:1} spec=A test=B\n' > "$f"
  open=$(status_open_decisions "$f")
  [ "$open" = "c1"$'\t'"spec-conflict"$'\t'"input={a:1,b:1} spec=A test=B" ] \
    || fail "spec-conflict with trace did not open blocking key: $open"

  # 2. Subsequent done:, failed:, blocked [key=c1]:, or needs-decision [key=c1]: do NOT clear/replace spec-conflict.
  printf 'done [at=1700000200]: worked around it\n' >> "$f"
  open=$(status_open_decisions "$f")
  [ "$open" = "c1"$'\t'"spec-conflict"$'\t'"input={a:1,b:1} spec=A test=B" ] \
    || fail "done: cleared an unresolved spec-conflict: $open"
  printf 'failed [at=1700000210]: interrupted\n' >> "$f"
  open=$(status_open_decisions "$f")
  [ "$open" = "c1"$'\t'"spec-conflict"$'\t'"input={a:1,b:1} spec=A test=B" ] \
    || fail "failed: cleared an unresolved spec-conflict: $open"
  printf 'blocked [at=1700000220] [key=c1]: waiting\n' >> "$f"
  printf 'needs-decision [at=1700000230] [key=c1]: question\n' >> "$f"
  open=$(status_open_decisions "$f")
  [ "$open" = "c1"$'\t'"spec-conflict"$'\t'"input={a:1,b:1} spec=A test=B" ] \
    || fail "blocked/needs-decision overwrote an unresolved spec-conflict: $open"

  # 3. resolved [key=c1]: closes the spec-conflict key.
  printf 'resolved [at=1700000300] [key=c1]: captain picked spec=A\n' >> "$f"
  open=$(status_open_decisions "$f")
  [ -z "$open" ] || fail "resolved [key=c1] did not close spec-conflict: $open"

  # 3b. captain-held [key=c2]: also closes the spec-conflict key.
  printf 'spec-conflict [at=1700000400] [key=c2]: input={x:0} spec=err test=ok\n' >> "$f"
  printf 'captain-held [at=1700000500] [key=c2]: held for captain\n' >> "$f"
  open=$(status_open_decisions "$f")
  [ -z "$open" ] || fail "captain-held [key=c2] did not close spec-conflict: $open"

  # 4. spec-conflict without a trace payload (empty after colon OR colonless) is flagged malformed and does not open.
  local bad='spec-conflict [at=1700000600] [key=empty]:   '
  local bad_colonless='spec-conflict [key=colonless]'
  local bad_colonless_at='spec-conflict [at=1700000605] [key=colonless2]'
  status_spec_conflict_malformed "$bad" || fail "empty-trace spec-conflict must be flagged malformed"
  status_spec_conflict_malformed "$bad_colonless" || fail "colonless spec-conflict must be flagged malformed"
  status_spec_conflict_malformed "$bad_colonless_at" || fail "stamped colonless spec-conflict must be flagged malformed"
  if status_spec_conflict_malformed 'spec-conflict [at=1700000600] [key=ok]: input={a:1}'; then
    fail "non-empty-trace spec-conflict must not be flagged malformed"
  fi
  printf '%s\n%s\n%s\n' "$bad" "$bad_colonless" "$bad_colonless_at" >> "$f"
  open=$(status_open_decisions "$f")
  [ -z "$open" ] || fail "malformed empty/colonless spec-conflict opened a key: $open"

  # 5. fm-status-append.sh reserve allows spec-conflict past ordinary cap, and refuses at cap+reserve.
  local cap_file="$dir/cap-task.status"
  printf 'working: 123456789012345678901234567890123456789012345678901234567890\n' > "$cap_file"
  if FM_STATUS_CAP_BYTES=64 FM_STATUS_CAP_RESERVE_BYTES=128 \
      "$ROOT/bin/fm-status-append.sh" "$cap_file" "working: should be refused at cap" >/dev/null 2>&1; then
    fail "working: was not refused at ordinary status cap"
  fi
  FM_STATUS_CAP_BYTES=64 FM_STATUS_CAP_RESERVE_BYTES=128 \
    "$ROOT/bin/fm-status-append.sh" "$cap_file" "spec-conflict [key=cap1]: input={x:1} spec=A test=B" >/dev/null \
    || fail "spec-conflict was refused when reserve bytes were available"
  grep -q 'spec-conflict \[key=cap1\]: input={x:1} spec=A test=B' "$cap_file" \
    || fail "spec-conflict line missing after reserve append"
  if FM_STATUS_CAP_BYTES=64 FM_STATUS_CAP_RESERVE_BYTES=128 \
      "$ROOT/bin/fm-status-append.sh" "$cap_file" "spec-conflict [key=cap2]: 01234567890123456789012345678901234567890123456789012345678901234567890123456789" >/dev/null 2>&1; then
    fail "spec-conflict was not refused once cap+reserve was exhausted"
  fi

  # 6. Custom FM_CAPTAIN_RE cannot swallow spec-conflict while keeping custom-regex filtering for other verbs.
  (
    FM_CAPTAIN_RE='^(needs-decision|blocked):'
    status_is_captain_relevant 'spec-conflict [at=1700000700] [key=c3]: input={a:1} spec=A test=B' \
      || fail "custom FM_CAPTAIN_RE swallowed spec-conflict"
    if status_is_captain_relevant 'done: finished'; then
      fail "custom FM_CAPTAIN_RE lost its filtering on done:"
    fi
  )

  pass "spec-conflict opens with trace, survives done:, closes on resolved/captain-held, flags empty/colonless malformed, uses cap reserve, and survives custom FM_CAPTAIN_RE"
}

test_dated_summary_never_ends_in_a_tab
test_fold_cost_does_not_scale_with_multibyte_open_set_width
test_spec_conflict_lifecycle
