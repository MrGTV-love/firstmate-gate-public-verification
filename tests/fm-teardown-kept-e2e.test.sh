#!/usr/bin/env bash
# Teardown kept-copy end-to-end retention and archive tests (split from tests/fm-teardown-closeout.test.sh).
set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

retained_field() {  # <record> <key>
  sed -n "s/^$2=//p" "$1" | head -n 1; sed -n "s/^$2=//p" "$1" | sed -n '2,$p'
}

# retained_preserved_is <label> <relative-file>: the task's preserve holds the copy's bytes of
# <relative-file>, compared with hashes of the copy itself, and its SHA256SUMS lists it.
retained_preserved_is() {
  local want have preserve
  # The preserve the record names, or the first preserve when there is no record yet.
  preserve=$(sed -n 's/^preserve=//p' "$(retained_record_path)" 2>/dev/null | head -n 1)
  [ -n "$preserve" ] || preserve=$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')
  want=$(shasum -a 256 "$FOREIGN_COPY/$2" | awk '{print $1}')
  have=$(shasum -a 256 "$preserve/files/$2" 2>/dev/null | awk '{print $1}')
  assert_equals "$want" "$have" "$1: the preserved $2 is not the copy's bytes"
  assert_grep "$want  $2" "$preserve/meta/SHA256SUMS" "$1: SHA256SUMS does not record $2"
}

# retained_recorded_answer: the driver's answer the record carries.
retained_recorded_answer() {
  sed -n 's/^answer-base64=//p' "$(retained_record_path)" | perl -MMIME::Base64 -0777 -ne 'print decode_base64($_)'
}

# retained_physical <path>: <path> with its folder resolved (pwd -P).
retained_physical() {
  printf '%s/%s\n' "$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" "${1##*/}"
}

# retained_tar_listing: the path and SHA-256 of every tar the stand-in driver wrote, read here.
retained_tar_listing() {
  find "$FOREIGN_SLOT/.claude/bug-evidence/worktree-preservation" -name '*.tar' -type f -exec shasum -a 256 {} + 2>/dev/null | LC_ALL=C sort
}

test_a_landed_task_closes_around_an_own_copy_the_driver_keeps() {
  local rc shape record answer
  for shape in enclosing reverse; do
    make_retained_case "retained-close-$shape" "$shape"
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    expect_code 0 "$rc" "retained-close-$shape: a landed, clean copy the driver keeps with its files saved must close the task: $(cat "$FOREIGN_CASE/stderr")"
    assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-close-$shape: the driver was not asked exactly once for one tar"
    retained_assert_closed "retained-close-$shape"
    retained_preserved_is "retained-close-$shape" notes/unique.dat
    record=$(retained_record_path)
    assert_equals "$(cd "$FOREIGN_SLOT" && pwd -P)" "$(retained_field "$record" slot)" "retained-close-$shape: the record names another slot"
    assert_equals cleanup_ignored_payload_archived_tree_retained "$(retained_field "$record" reason)" "retained-close-$shape: the record does not carry the driver's reason"
    case "$(retained_field "$record" recorded-at)" in 20*Z) ;; *) fail "retained-close-$shape: the record carries no time" ;; esac
    case "$(sed -n 3p "$record")" in identity=[0-9]*:[0-9]*) ;; *) fail "retained-close-$shape: the record carries no identity" ;; esac
    assert_equals "task slot preserve reason recorded-at head status-sha256 payload-sha256 answer-base64 task-closed" "$(sed -n '5,$p' "$record" | sed 's/=.*//' | paste -sd ' ' -)" "retained-close-$shape: the record does not hold exactly its fields"
    assert_equals task-x1 "$(retained_field "$record" task-closed)" "retained-close-$shape: the completed close did not mark the record"
    retained_preserved_is "retained-close-$shape" .claude/channel-outbox/a.jsonl
    answer=$(retained_recorded_answer)
    assert_equals '[".claude/channel-outbox/a.jsonl",".claude/channel-outbox/b.jsonl"]' "$(printf '%s' "$answer" | jq -c .unique_ignored_paths)" "retained-close-$shape: the record does not carry the driver's unique paths"
    # Both paths are compared physically (on macOS /tmp is /private/tmp).
    assert_equals "$(retained_physical "$(retained_tar_listing | awk '{print $2}')")" "$(retained_physical "$(printf '%s' "$answer" | jq -r '.ignored_payload_preservation[-1].archive_path')")" "retained-close-$shape: the recorded archive is not the tar the driver wrote"
    assert_equals "$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')" "$(retained_field "$record" preserve)" "retained-close-$shape: the record does not name the preserve"
    kept_assert_lacks 'REFUSED' "$FOREIGN_CASE/stderr" "retained-close-$shape: a close that succeeded printed a refusal"
    assert_equals 1 "$(cat "$FOREIGN_CASE/stdout" "$FOREIGN_CASE/stderr" | grep -c "notice: own nested copy $FOREIGN_COPY was kept")" "retained-close-$shape: the kept copy was not reported exactly once"
    assert_absent "$FOREIGN_CASE/data/task-x1/vernant-closeout."* "retained-close-$shape: a close saved a refusal output"
  done
  pass "a landed task whose own copy the driver keeps closes: the copy, the slot and its lease are untouched, the driver's verified archive and the task's preserve hold the unique files, and one record names the copy and the answer"
}

test_a_retry_of_an_unchanged_kept_copy_asks_the_driver_nothing() {
  local rc record
  make_retained_case retained-retry enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  : > "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-retry: a slot that cannot be leased must refuse the close: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep 'could not be durably leased' "$FOREIGN_CASE/stderr" "retained-retry: the refusal did not say why"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-retry: run 1 should have asked the driver once"
  record=$(retained_record_path)
  assert_present "$record" "retained-retry: run 1 wrote no record"
  assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-retry: the refused close removed the task record"
  cp "$record" "$FOREIGN_CASE/record.run1"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-retry: run 2 must refuse for the same cause: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-retry: an unchanged copy asked the driver again"
  assert_absent "$FOREIGN_CASE/data/task-x1/vernant-closeout."* "retained-retry: a retry saved another driver output"
  cmp -s "$FOREIGN_CASE/record.run1" "$record" || fail "retained-retry: the unchanged copy's record was rewritten"
  rm -f "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-retry: run 3 with a lease must close: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-retry: the closing run asked the driver again"
  assert_equals 1 "$(find "$FOREIGN_CASE/data/copy-sweep/retained" -type f | wc -l | tr -d ' ')" "retained-retry: a second record was written"
  pass "a retry of an unchanged kept copy makes no driver call, writes no tar, no saved output and no second record, and closes once the slot can be leased"
}

test_a_changed_kept_copy_is_assessed_afresh() {
  local rc record change
  local base first added
  for change in more-ignored opencode-entry tab-name link-newline dirty-tracked unlanded; do
    make_retained_case "retained-changed-$change" enclosing
    held_plain_get_slot "$FOREIGN_CASE"
    : > "$FOREIGN_CASE/no-lease-command"
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    expect_code 1 "$rc" "retained-changed-$change: run 1 must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
    record=$(retained_record_path)
    cp "$record" "$FOREIGN_CASE/record.run1"
    base=$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')
    first=$(kept_tree "$base")
    cp "$base/meta/SHA256SUMS" "$FOREIGN_CASE/sums.run1"
    case "$change" in
      more-ignored) printf 'more\n' > "$FOREIGN_COPY/notes/unique.dat" ;;
      opencode-entry)
        printf '%s\n' '.opencode/' >> "$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)"
        mkdir -p "$FOREIGN_COPY/.opencode"; printf 'oc\n' > "$FOREIGN_COPY/.opencode/new.json"
        ;;
      tab-name) printf 'tab\n' > "$FOREIGN_COPY/.claude/channel-outbox/a	b.jsonl" ;;
      link-newline) perl -e 'symlink("a.jsonl\n", $ARGV[0]) or die' "$FOREIGN_COPY/.claude/channel-outbox/link" ;;
      dirty-tracked) printf 'edit\n' > "$FOREIGN_COPY/untracked.txt" ;;
      unlanded) held_foreign_unlanded "$FOREIGN_COPY" ;;
    esac
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    expect_code 1 "$rc" "retained-changed-$change: run 2 must refuse: $(cat "$FOREIGN_CASE/stderr")"
    case "$change" in
      more-ignored|opencode-entry|tab-name|link-newline)
        assert_equals "2 2" "$(retained_call_count) $(retained_tar_count)" "retained-changed-$change: a changed copy that passes every proof was not evaluated again"
        assert_grep 'could not be durably leased' "$FOREIGN_CASE/stderr" "retained-changed-$change: run 2 did not reach the lease check"
        cmp -s "$FOREIGN_CASE/record.run1" "$record" && fail "retained-changed-$change: the stale record was not replaced"
        # No earlier preserved byte is overwritten or removed. A changed selected file goes
        # beside the earlier preserve; a new payload-only entry is copied into the earlier
        # preserve, which still agrees with the copy, and only that entry and its line are added.
        case "$change" in
          more-ignored) assert_equals "$first" "$(kept_tree "$base")" "retained-changed-$change: the earlier preserve changed" ;;
          *)
            case "$change" in
              opencode-entry) added=.opencode/new.json ;;
              tab-name) added=".claude/channel-outbox/a	b.jsonl" ;;
              link-newline) added=.claude/channel-outbox/link ;;
            esac
            assert_equals "$(printf '%s\n' "$first" | grep -v '^F \./meta/SHA256SUMS ')" "$(kept_tree "$base" | grep -v '^F \./meta/SHA256SUMS ' | grep -vF " ./files/$added ")" "retained-changed-$change: the earlier preserve lost or changed an entry, or gained one other than $added"
            { [ -e "$base/files/$added" ] || [ -L "$base/files/$added" ]; } || fail "retained-changed-$change: $added was not copied into the agreeing earlier preserve"
            assert_equals "$(cat "$FOREIGN_CASE/sums.run1")" "$(head -n "$(wc -l < "$FOREIGN_CASE/sums.run1")" "$base/meta/SHA256SUMS")" "retained-changed-$change: an earlier SHA256SUMS line changed"
            ;;
        esac
        case "$change" in
          more-ignored) retained_preserved_is "retained-changed-$change" notes/unique.dat ;;
          opencode-entry) retained_preserved_is "retained-changed-$change" .opencode/new.json ;;
          tab-name) retained_preserved_is "retained-changed-$change" ".claude/channel-outbox/a	b.jsonl" ;;
          link-newline)
            assert_equals "$(printf 'a.jsonl\n' | od -An -tx1 | tr -d ' \n')" "$(perl -e 'print unpack("H*", readlink($ARGV[0]) // "")' "$(sed -n 's/^preserve=//p' "$record")/files/.claude/channel-outbox/link")" "retained-changed-$change: the link target's trailing newline was not preserved"
            ;;
        esac
        ;;
      *)
        assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-changed-$change: a changed copy that fails a proof reached the driver"
        assert_grep 'REFUSED' "$FOREIGN_CASE/stderr" "retained-changed-$change: the refusal named no cause"
        cmp -s "$FOREIGN_CASE/record.run1" "$record" || fail "retained-changed-$change: a refused copy's record was rewritten"
        ;;
    esac
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-changed-$change: the task record was removed"
    assert_present "$FOREIGN_COPY/.git" "retained-changed-$change: the copy was removed"
  done
  pass "a kept copy whose ignored files, tracked status or HEAD changed is assessed afresh: still-eligible goes to the driver again, failing a proof refuses before any driver call"
}

# A kept copy in a slot another live task still works in (the peer route) cannot
# be held under this task's lease, so the close refuses, and its retry, with the
# record matching, asks the driver nothing.
test_a_kept_copy_in_a_slot_a_peer_works_in_refuses_and_its_retry_asks_the_driver_nothing() {
  local rc record peer run
  make_retained_case retained-peer enclosing
  peer=$FOREIGN_SLOT/peer-copy
  mkdir -p "$peer"
  fm_write_meta "$FOREIGN_CASE/state/task-y1.meta" \
    "window=firstmate:fm-task-y1" "endpoint_task_id=task-y1" \
    "worktree=$peer" "branch=fm/task-y1" "project=$FOREIGN_CASE/project" \
    "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-y1" \
    "prior_worktree=$FOREIGN_SLOT"
  record=$(retained_record_path)
  for run in 1 2; do
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    expect_code 1 "$rc" "retained-peer: run $run of a kept-copy close in the peer route must refuse: $(cat "$FOREIGN_CASE/stderr")"
    assert_grep "REFUSED: own nested copy $FOREIGN_COPY was kept by Vernant's closeout driver (record $record)" "$FOREIGN_CASE/stderr" "retained-peer: run $run did not name the kept copy and its record"
    assert_grep 'which another live task still works in' "$FOREIGN_CASE/stderr" "retained-peer: run $run did not say why"
    assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-peer: run $run did not leave the driver asked exactly once"
    assert_present "$record" "retained-peer: run $run left no record"
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-peer: run $run removed the task record"
    assert_equals in_flight "$(backlog_row_state "$FOREIGN_CASE")" "retained-peer: run $run moved the backlog item"
    held_fingerprint "$FOREIGN_COPY" | cmp -s - "$FOREIGN_CASE/held-before.$(basename "$FOREIGN_COPY")" || fail "retained-peer: run $run changed the kept copy"
    assert_absent "$FOREIGN_CASE/treehouse.log" "retained-peer: run $run returned the pool slot"
    [ "$run" = 2 ] || cp "$record" "$FOREIGN_CASE/record.run1"
  done
  cmp -s "$FOREIGN_CASE/record.run1" "$record" || fail "retained-peer: the retry rewrote the matching record"
  pass "a kept-copy close in a slot a peer still works in refuses with the copy and its record named, and its retry asks the driver nothing"
}

# retained_variant <variant> <plain|force> [label]: the C1 fixture with one fact changed
# (or none, for c1-input), run with or without --force and the --drop-file it needs.
# Sets RV_DISPOSITION to what survived and the exit class.
retained_variant() {
  local variant=$1 mode=$2 hash preserve inner exclude
  local -a driver_env=(FM_STUB_CLOSEOUT=retained)
  make_retained_case "retained-$variant-$mode${3:+-$3}" enclosing
  hash=$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')
  preserve=$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$hash
  case "$variant" in
    c1-input) ;;
    unlanded) held_foreign_unlanded "$FOREIGN_COPY" ;;
    dirty) printf 'edit\n' > "$FOREIGN_COPY/untracked.txt" ;;
    changed-during-driver) driver_env+=("FM_STUB_AFTER=printf 'changed\\n' > '$FOREIGN_COPY/notes/unique.dat'") ;;
    removed-from-preserve) driver_env+=("FM_STUB_AFTER=rm -f '$preserve/files/notes/unique.dat'") ;;
    driver-path-directory) driver_env+=("FM_STUB_UNIQUE=.claude/channel-outbox/") ;;
    driver-path-differs) driver_env+=("FM_STUB_AFTER=mkdir -p '$preserve/files/.claude/channel-outbox' && printf 'different\\n' > '$preserve/files/.claude/channel-outbox/a.jsonl'") ;;
    driver-path-differs-second) driver_env+=("FM_STUB_AFTER=mkdir -p '$preserve/files/.claude/channel-outbox' && printf 'different\\n' > '$preserve/files/.claude/channel-outbox/b.jsonl'") ;;
    driver-path-gone) driver_env+=("FM_STUB_UNIQUE=.claude/channel-outbox/a.jsonl .claude/channel-outbox/missing.jsonl") ;;
    driver-path-escapes) driver_env+=("FM_STUB_UNIQUE=.claude/channel-outbox/a.jsonl ../outside.dat") ;;
    empty-path) driver_env+=('FM_STUB_UNIQUE_JSON=[""]') ;;
    archive-sha-differs) driver_env+=(FM_STUB_ARCHIVE_SHA=0000000000000000000000000000000000000000000000000000000000000000) ;;
    lease-conflict) driver_env+=(FM_STUB_REASON=cleanup_lease_conflict) ;;
    live-or-unknown) driver_env+=(FM_STUB_REASON=cleanup_skipped_live_or_unknown) ;;
    policy-not-allowed) driver_env+=(FM_STUB_REASON=cleanup_policy_not_allowed) ;;
    other-exit) driver_env+=(FM_STUB_EXIT=4) ;;
    json-broken) driver_env+=(FM_STUB_JSON=broken) ;;
    json-two) driver_env+=(FM_STUB_JSON=two) ;;
    json-no-unique) driver_env+=(FM_STUB_JSON=nounique) ;;
    json-unique-string) driver_env+=(FM_STUB_JSON=uniquestring) ;;
    reason-invented) driver_env+=(FM_STUB_REASON=cleanup_reason_no_list_holds) ;;
    same-repo-worktree)
      # A linked worktree of the same repository: the existing predicate lets it
      # stand, so the kept route is not what refuses this copy.
      git -C "$FOREIGN_CASE/project" worktree add -q -b fm/inner-lane "$FOREIGN_COPY/inner-wt" main
      exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
      printf '%s\n' 'inner-wt/' >> "$exclude"
      ;;
    other-repo)
      inner=$FOREIGN_COPY/other-repo
      mkdir -p "$inner"
      git -C "$inner" init -q
      exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
      printf '%s\n' 'other-repo/' >> "$exclude"
      ;;
  esac
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  RV_DRIVER_ENV=("${driver_env[@]}")
  retained_variant_run "$mode"
}

# retained_variant_run <plain|force>: runs teardown once more on the current
# variant case with its driver environment; sets RV_DISPOSITION.
retained_variant_run() {
  local rc=0
  FOREIGN_TEARDOWN_ARGS=()
  [ "$1" = plain ] || FOREIGN_TEARDOWN_ARGS=(--force --drop-file "$(fm_test_drop_file)")
  run_foreign_teardown rc "${RV_DRIVER_ENV[@]}"
  FOREIGN_TEARDOWN_ARGS=()
  RV_DISPOSITION="exit=$([ "$rc" = 0 ] && echo 0 || echo nonzero) task-record=$([ -e "$FOREIGN_CASE/state/task-x1.meta" ] && echo kept || echo removed)"
  RV_DISPOSITION="$RV_DISPOSITION backlog=$(backlog_row_state "$FOREIGN_CASE") copy=$([ -e "$FOREIGN_COPY/.git" ] && echo kept || echo gone)"
  RV_DISPOSITION="$RV_DISPOSITION slot-returned=$([ -e "$FOREIGN_CASE/treehouse.log" ] && echo yes || echo no) record=$([ -e "$(retained_record_path)" ] && echo written || echo none)"
  RV_DISPOSITION="$RV_DISPOSITION driver-calls=$(retained_call_count) tars=$(retained_tar_count)"
}

# C3: every other state refuses with its cause and leaves the copy, the slot and the task
# record; --force waives none of the kept route's proofs. An answer that keeps the copy is
# recorded whatever else it holds; any other driver answer refuses as before, unrecorded.
test_every_other_state_of_an_own_copy_the_driver_keeps_still_refuses() {
  local variant plain force want
  for variant in c1-input same-repo-worktree driver-path-directory unlanded dirty changed-during-driver removed-from-preserve driver-path-differs driver-path-differs-second driver-path-gone driver-path-escapes empty-path archive-sha-differs json-no-unique json-unique-string other-repo lease-conflict live-or-unknown policy-not-allowed other-exit json-broken json-two reason-invented; do
    retained_variant "$variant" plain
    plain=$RV_DISPOSITION
    case "$variant" in
      c1-input|same-repo-worktree|driver-path-directory) want="exit=0 task-record=removed backlog=done copy=kept slot-returned=no record=written driver-calls=1 tars=1" ;;
      unlanded|dirty) want="exit=nonzero task-record=kept backlog=in_flight copy=kept slot-returned=no record=none driver-calls=0 tars=0" ;;
      changed-during-driver|removed-from-preserve|driver-path-differs|driver-path-differs-second|driver-path-gone|driver-path-escapes|empty-path|archive-sha-differs|json-no-unique|json-unique-string|other-repo)
        want="exit=nonzero task-record=kept backlog=in_flight copy=kept slot-returned=no record=written driver-calls=1 tars=1" ;;
      *) want="exit=nonzero task-record=kept backlog=in_flight copy=kept slot-returned=no record=none driver-calls=1 tars=1" ;;
    esac
    assert_equals "$want" "$plain" "$variant: wrong disposition: $plain"
    case "$variant" in
      c1-input|same-repo-worktree|driver-path-directory) ;;
      unlanded) assert_grep 'not landed' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      changed-during-driver) assert_grep 'changed while Vernant' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      removed-from-preserve|driver-path-differs|driver-path-differs-second) assert_grep 'does not hold every ignored file' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      driver-path-gone|driver-path-escapes) assert_grep 'which is not a plain path inside the copy' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      archive-sha-differs) assert_grep 'does not have the SHA-256 it recorded' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      empty-path|json-no-unique|json-unique-string) assert_grep 'its recorded answer does not name a restore-verified archive' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      dirty|other-repo) assert_grep 'REFUSED' "$FOREIGN_CASE/stderr" "$variant: the refusal named no cause" ;;
      *) assert_grep "Vernant's closeout driver did not release own nested copy $FOREIGN_COPY (exit" "$FOREIGN_CASE/stderr" "$variant: the driver refusal was not reported" ;;
    esac
    retained_variant "$variant" force
    force=$RV_DISPOSITION
    case "$variant" in
      # --force already waives the task's own landed and clean proof before the driver (the
      # captain's authorization to discard assigned work), so the driver is asked once here,
      # as on the base; the kept route's own proof then refuses the copy it keeps.
      unlanded|dirty) assert_equals "exit=nonzero task-record=kept backlog=in_flight copy=kept slot-returned=no record=written driver-calls=1 tars=1" "$force" "$variant: --force changed what survived: $force" ;;
      *) assert_equals "$plain" "$force" "$variant: --force changed the disposition: $force" ;;
    esac
  done
  pass "each other state of an own copy the driver keeps refuses with its cause and the same disposition with and without --force, and the clean input closes the same way with --force"
}

# F6, C2 (post-driver): a kept copy refused from the driver's recorded answer refuses again on
# two unchanged retries without the driver, a tar or a saved output, with and without --force.
test_a_stable_refusal_after_the_driver_asks_the_driver_nothing_on_retry() {
  local entry variant mode run want
  want="exit=nonzero task-record=kept backlog=in_flight copy=kept slot-returned=no record=written driver-calls=1 tars=1"
  for entry in empty-path:plain archive-sha-differs:plain json-no-unique:plain other-repo:plain unlanded:force dirty:force; do
    variant=${entry%:*}
    mode=${entry#*:}
    retained_variant "$variant" "$mode" stable
    assert_equals "$want" "$RV_DISPOSITION" "stable-$variant: run 1 wrong disposition"
    retained_tar_listing > "$FOREIGN_CASE/tars.run1"
    for run in 2 3; do
      retained_variant_run "$mode"
      assert_equals "$want" "$RV_DISPOSITION" "stable-$variant: run $run asked the driver again or changed what survived"
      retained_tar_listing | cmp -s - "$FOREIGN_CASE/tars.run1" || fail "stable-$variant: run $run changed the tars"
      assert_absent "$FOREIGN_CASE/data/task-x1/vernant-closeout."* "stable-$variant: run $run saved a driver output"
      assert_grep 'REFUSED' "$FOREIGN_CASE/stderr" "stable-$variant: run $run did not refuse by name"
    done
  done
  pass "a kept copy refused from the driver's recorded answer (an empty path, an archive hash that does not match, no unique list, another repository, a forced unlanded or dirty copy) asks the driver once across two retries"
}

# (d) from the record: a kept copy whose preserve lost a selected file refuses; the next run's
# preservation rebuilds the preserve from the unchanged copy, and the record then closes the
# task without asking the driver.
test_a_kept_copy_whose_cause_went_closes_from_its_record_without_the_driver() {
  local rc preserve
  make_retained_case retained-cause-went enclosing
  preserve=$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained "FM_STUB_AFTER=rm -f '$preserve/files/notes/unique.dat'"
  expect_code 1 "$rc" "retained-cause-went: a preserve without a selected file must refuse: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-cause-went: run 1 did not ask the driver once"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-cause-went: the copy preserved again beside the first must let the record close the task: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-cause-went: the closing run asked the driver"
  retained_assert_closed retained-cause-went
  retained_preserved_is retained-cause-went notes/unique.dat
  pass "a kept copy whose cause went (preserved again beside the preserve that lost a file, which is left as it is) closes from its record without the driver"
}

# A kept copy whose only ignored files are under .claude has nothing the entry plan preserves,
# so the entry check never compares the preserve parent with the run directory. When the
# preserve parent is on another filesystem (a `stat` stand-in, with a `perl` stand-in whose
# rename fails across devices as rename(2) does), the widened preserve must still be built and
# the task must close.
test_a_kept_copy_with_only_claude_files_closes_when_its_preserve_is_on_another_filesystem() {
  local rc root real_perl
  make_retained_case retained-xdev-preserve enclosing
  rm -f "$FOREIGN_COPY/notes/unique.dat"
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  root="$FOREIGN_CASE/data/task-x1/nested-copy-preserved"
  mkdir -p "$root"
  teardown_test_fake_other_device "$FOREIGN_CASE/fakebin" "$root"
  real_perl=$(command -v perl)
  cat > "$FOREIGN_CASE/fakebin/perl" <<SH
#!/usr/bin/env bash
if [ "\$#" = 5 ] && [ "\$1" = -e ] && [ "\$2" = 'rename(\$ARGV[0], \$ARGV[1]) or exit 1' ] && [ "\$3" = -- ]; then
  case "\$(uname -s)" in Darwin|*BSD) flag=-f ;; *) flag=-c ;; esac
  [ "\$(stat \$flag %d "\${4%/*}")" = "\$(stat \$flag %d "\${5%/*}")" ] || exit 1
fi
exec "$real_perl" "\$@"
SH
  chmod +x "$FOREIGN_CASE/fakebin/perl"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-xdev-preserve: a kept copy whose preserve is on another filesystem must close: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-xdev-preserve: the driver was not asked exactly once for one tar"
  retained_assert_closed retained-xdev-preserve
  retained_preserved_is retained-xdev-preserve .claude/channel-outbox/a.jsonl
  retained_preserved_is retained-xdev-preserve .claude/channel-outbox/b.jsonl
  assert_equals '' "$(find "$root" "$FOREIGN_CASE/state" -name '.staging-own-*' -o -name 'ignored-own-*' 2>/dev/null)" "retained-xdev-preserve: a staging directory was left behind"
  pass "a kept copy with only .claude ignored files closes, its widened preserve built, when the preserve parent is on another filesystem from the run directory"
}

# C1 (f): the close and every later run leave the task's preserve, the driver's tars and the
# saved outputs as they were before (each tar's SHA-256 read before the close).
test_the_preserve_and_the_archives_survive_the_close_and_every_later_run() {
  local rc tardir tars_before outputs_before run
  make_retained_case retained-survive enclosing
  tardir=$FOREIGN_SLOT/.claude/bug-evidence/worktree-preservation
  mkdir -p "$tardir" "$FOREIGN_CASE/data/task-x1"
  printf 'earlier archive\n' > "$tardir/stub-ordinary_cleanup-0.tar"
  printf 'earlier output\n' > "$FOREIGN_CASE/data/task-x1/vernant-closeout.seed1"
  tars_before=$(retained_tar_listing)
  outputs_before=$(shasum -a 256 "$FOREIGN_CASE/data/task-x1/vernant-closeout.seed1")
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-survive: the close must succeed: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "$tars_before" "$(retained_tar_listing | grep -F "$tardir/stub-ordinary_cleanup-0.tar")" "retained-survive: the close changed a tar that existed before it"
  retained_tar_listing > "$FOREIGN_CASE/tars.after-close"
  for run in 1 2; do
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    assert_equals "1 2" "$(retained_call_count) $(retained_tar_count)" "retained-survive: later run $run asked the driver or wrote a tar"
    retained_tar_listing | cmp -s - "$FOREIGN_CASE/tars.after-close" || fail "retained-survive: later run $run changed a tar"
    assert_equals "$outputs_before" "$(shasum -a 256 "$FOREIGN_CASE/data/task-x1/vernant-closeout.seed1")" "retained-survive: later run $run changed a saved output"
    retained_preserved_is "retained-survive run $run" notes/unique.dat
  done
  pass "the task's preserve, every tar and every saved output that existed before the close keep their bytes through the close and later runs"
}

# C1 (config): the production default interpreter (<slot>/.venv/bin/python, with
# FM_TEARDOWN_VERNANT_PYTHON truly unset, and set to an empty string) and the explicit
# override give the same close; a missing default interpreter refuses and removes nothing.
test_the_default_driver_interpreter_and_the_override_close_the_same_way() {
  local rc mode
  for mode in default default-empty override missing missing-empty override-missing; do
    make_retained_case "retained-config-$mode" enclosing
    case "$mode" in
      default)
        mkdir -p "$FOREIGN_SLOT/.venv/bin"
        cp "$FOREIGN_CASE/vernant-python" "$FOREIGN_SLOT/.venv/bin/python"
        chmod +x "$FOREIGN_SLOT/.venv/bin/python"
        RETAINED_UNSET_PYTHON=1 run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
        ;;
      default-empty)
        mkdir -p "$FOREIGN_SLOT/.venv/bin"
        cp "$FOREIGN_CASE/vernant-python" "$FOREIGN_SLOT/.venv/bin/python"
        chmod +x "$FOREIGN_SLOT/.venv/bin/python"
        run_foreign_teardown rc FM_STUB_CLOSEOUT=retained FM_TEARDOWN_VERNANT_PYTHON=
        ;;
      override) run_foreign_teardown rc FM_STUB_CLOSEOUT=retained ;;
      missing) RETAINED_UNSET_PYTHON=1 run_foreign_teardown rc FM_STUB_CLOSEOUT=retained ;;
      missing-empty) run_foreign_teardown rc FM_STUB_CLOSEOUT=retained FM_TEARDOWN_VERNANT_PYTHON= ;;
      override-missing)
        mkdir -p "$FOREIGN_SLOT/.venv/bin"
        cp "$FOREIGN_CASE/vernant-python" "$FOREIGN_SLOT/.venv/bin/python"
        chmod +x "$FOREIGN_SLOT/.venv/bin/python"
        run_foreign_teardown rc FM_STUB_CLOSEOUT=retained "FM_TEARDOWN_VERNANT_PYTHON=$FOREIGN_CASE/no-such-python"
        ;;
    esac
    if [ "$mode" = missing ] || [ "$mode" = missing-empty ] || [ "$mode" = override-missing ]; then
      assert_grep 'is not available' "$FOREIGN_CASE/stderr" "retained-config-$mode: the refusal did not say the interpreter is not available"
      expect_code 1 "$rc" "retained-config-$mode: a missing default interpreter must refuse: $(cat "$FOREIGN_CASE/stderr")"
      assert_equals "0 0" "$(retained_call_count) $(retained_tar_count)" "retained-config-$mode: the driver ran without an interpreter"
      assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-config-$mode: the refusal removed the task record"
      assert_present "$FOREIGN_COPY/.git" "retained-config-$mode: the copy was removed"
      kept_assert_lacks 'complete' "$FOREIGN_CASE/stdout" "retained-config-$mode: the task closed"
    else
      expect_code 0 "$rc" "retained-config-$mode: the close must succeed: $(cat "$FOREIGN_CASE/stderr")"
      assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-config-$mode: the driver was not asked exactly once"
      retained_assert_closed "retained-config-$mode"
    fi
  done
  pass "the default interpreter and the explicit override close the kept-copy task the same way, and a missing default interpreter refuses with nothing removed"
}

# C2 (legacy): a copy that already holds driver tars and saved outputs, with no
# retained record, is asked once on the first teardown after the change (one named
# extra tar), and the later runs add nothing.
test_the_first_teardown_of_a_copy_that_already_holds_tars_asks_the_driver_once() {
  local rc run tardir
  make_retained_case retained-legacy enclosing
  tardir=$FOREIGN_SLOT/.claude/bug-evidence/worktree-preservation
  mkdir -p "$tardir" "$FOREIGN_CASE/data/task-x1"
  for run in 1 2 3; do
    printf 'archive %s\n' "$run" > "$tardir/stub-ordinary_cleanup-$run.tar"
  done
  printf '{"allowed": false, "reason": "cleanup_ignored_payload_archived_tree_retained", "retained_worktree_path": "%s"}\n' "$FOREIGN_COPY" > "$FOREIGN_CASE/data/task-x1/vernant-closeout.seed1"
  assert_equals "0 3" "$(retained_call_count) $(retained_tar_count)" "retained-legacy: the seeded state is wrong"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-legacy: the first run must close: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 4" "$(retained_call_count) $(retained_tar_count)" "retained-legacy: the first run did not ask the driver once for exactly one more tar"
  retained_assert_closed retained-legacy
  for run in 2 3; do
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    assert_equals "1 4" "$(retained_call_count) $(retained_tar_count)" "retained-legacy: run $run added a driver call or a tar"
  done
  pass "a copy that already holds driver tars is asked once on the first teardown, with one more tar, and later runs add none"
}

# C2 (changed) (head-only): a move of HEAD to another landed commit, with the ignored
# payload unchanged, asks the driver exactly once more (one named extra tar), and a
# further unchanged run adds nothing.
test_a_head_only_change_of_a_kept_copy_asks_the_driver_exactly_once_more() {
  local rc record head
  make_retained_case retained-head-only enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  : > "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-head-only: run 1 must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-head-only: run 1 should have asked the driver once"
  record=$(retained_record_path)
  cp "$record" "$FOREIGN_CASE/record.run1"
  git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'another landed commit'
  head=$(git -C "$FOREIGN_COPY" rev-parse HEAD)
  git -C "$FOREIGN_CASE/project" fetch -q "$FOREIGN_COPY" HEAD
  git -C "$FOREIGN_CASE/project" update-ref refs/heads/main FETCH_HEAD
  add_gh_pr_merged_for_head "$FOREIGN_CASE" "$head"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-head-only: run 2 must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "2 2" "$(retained_call_count) $(retained_tar_count)" "retained-head-only: a HEAD-only change did not ask the driver exactly once more"
  cmp -s "$FOREIGN_CASE/record.run1" "$record" && fail "retained-head-only: the stale record was not replaced"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "2 2" "$(retained_call_count) $(retained_tar_count)" "retained-head-only: an unchanged run after the change asked the driver again"
  pass "a move of HEAD alone asks the driver exactly once more, with one more tar, and the next unchanged run adds none"
}

# C2 (changed): a genuinely changed ignored payload is assessed again with exactly one driver
# call and one tar per change of the payload, whatever changed (a new entry the driver does not
# name, changed bytes, a second distinct change, a return to an earlier payload), and the same
# payload never asks again.
test_a_changed_payload_is_archived_once_per_change_and_never_again_while_unchanged() {
  local rc step want=1 run
  make_retained_case retained-p3 enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  : > "$FOREIGN_CASE/no-lease-command"
  for step in none new-entry changed-bytes second-change earlier-payload; do
    case "$step" in
      none) ;;
      new-entry) printf 'three\n' > "$FOREIGN_COPY/.claude/channel-outbox/c.jsonl"; want=$((want + 1)) ;;
      changed-bytes) printf 'two2\n' > "$FOREIGN_COPY/.claude/channel-outbox/a.jsonl"; want=$((want + 1)) ;;
      second-change) printf 'two3\n' > "$FOREIGN_COPY/.claude/channel-outbox/a.jsonl"; want=$((want + 1)) ;;
      earlier-payload) printf 'two2\n' > "$FOREIGN_COPY/.claude/channel-outbox/a.jsonl"; want=$((want + 1)) ;;
    esac
    for run in 1 2; do
      run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
      expect_code 1 "$rc" "retained-p3 $step run $run: must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
      assert_equals "$want $want" "$(retained_call_count) $(retained_tar_count)" "retained-p3 $step run $run: wrong driver calls and tars"
    done
  done
  pass "each change of the ignored payload causes exactly one driver call and one tar, a return to an earlier payload counts as a change, and the same payload never asks again"
}

# C2 (changed): a replaced creation lock is a different copy state and is asked again.
test_a_replaced_creation_lock_of_a_kept_copy_asks_the_driver_once_more() {
  local rc pid
  make_retained_case retained-lock enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  : > "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-lock: run 1 should have asked the driver once"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-lock: an unchanged retry asked the driver"
  git -C "$FOREIGN_CASE/project" worktree unlock "$FOREIGN_COPY"
  sleep 0.1 & pid=$!
  wait "$pid" 2>/dev/null || true
  git -C "$FOREIGN_CASE/project" worktree lock --reason "vernant-session-active owner=launcher:$pid launcher=$pid" "$FOREIGN_COPY"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "2 2" "$(retained_call_count) $(retained_tar_count)" "retained-lock: a replaced creation lock was not assessed again exactly once"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "2 2" "$(retained_call_count) $(retained_tar_count)" "retained-lock: the retry after the replaced lock asked the driver"
  pass "a replaced creation lock of a kept copy asks the driver exactly once more and its retry asks nothing"
}

# (a): an anchored but unlanded commit, or an untracked .claude file, is refused; without
# --force before the driver, with --force by the kept route's own proof after it; the retry asks
# the driver nothing either way.
test_the_kept_route_refuses_an_anchored_but_unlanded_commit_and_an_untracked_claude_file() {
  local rc shape sha mode want
  for shape in anchored-unlanded untracked-claude; do
    for mode in plain force; do
      make_retained_case "retained-proof-$shape-$mode" enclosing
      case "$shape" in
        anchored-unlanded)
          printf 'new work\n' > "$FOREIGN_COPY/work.txt"
          git -C "$FOREIGN_COPY" add work.txt
          git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -qm "unlanded work"
          sha=$(git -C "$FOREIGN_COPY" rev-parse HEAD)
          git -C "$FOREIGN_CASE/project" update-ref "refs/fm/custody/task-x1/$sha" "$sha"
          ;;
        untracked-claude)
          printf 'new work\n' > "$FOREIGN_COPY/.claude/new-work.txt"
          ;;
      esac
      held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
      FOREIGN_TEARDOWN_ARGS=()
      [ "$mode" = plain ] || FOREIGN_TEARDOWN_ARGS=(--force --drop-file "$(fm_test_drop_file)")
      run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
      expect_code 1 "$rc" "retained-proof-$shape-$mode: work that is not landed or not clean must not be closed over: $(cat "$FOREIGN_CASE/stderr")"
      assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-proof-$shape-$mode: the task record was removed"
      assert_present "$FOREIGN_COPY/.git" "retained-proof-$shape-$mode: the copy was removed"
      assert_grep 'REFUSED' "$FOREIGN_CASE/stderr" "retained-proof-$shape-$mode: no cause was printed"
      want=$(retained_call_count)
      run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
      FOREIGN_TEARDOWN_ARGS=()
      expect_code 1 "$rc" "retained-proof-$shape-$mode: the retry must refuse again: $(cat "$FOREIGN_CASE/stderr")"
      assert_equals "$want" "$(retained_call_count)" "retained-proof-$shape-$mode: an unchanged retry asked the driver again"
    done
  done
  pass "a kept copy with an anchored but unlanded commit or an untracked .claude file is refused, with and without --force, and its retry asks the driver nothing"
}

# C3 (a2), the shape where the ordinary proof passes: the task's current copy is the pool slot
# (clean and landed), and its prior copy, nested in the slot and locked by Vernant, holds a
# commit only a custody ref keeps. The pre-driver proof accepts a held prior copy, so
# the driver IS asked (1 call, 1 tar); the kept route then proves the copy itself and refuses it
# (a custody ref alone does not land it), and keeps the task, the copy, the slot and its claim.
# Two retries, with and without --force, add no driver call and no tar.
test_an_anchor_only_prior_copy_passes_the_ordinary_proof_and_is_refused_by_the_kept_route_after_the_driver() {
  local rc mode sha run
  for mode in plain force; do
    make_retained_case "retained-anchor-after-driver-$mode" reverse
    printf 'new work\n' > "$FOREIGN_COPY/work.txt"
    git -C "$FOREIGN_COPY" add work.txt
    git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -qm "unlanded work"
    sha=$(git -C "$FOREIGN_COPY" rev-parse HEAD)
    git -C "$FOREIGN_CASE/project" update-ref "refs/fm/custody/task-x1/$sha" "$sha"
    held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
    FOREIGN_TEARDOWN_ARGS=()
    [ "$mode" = plain ] || FOREIGN_TEARDOWN_ARGS=(--force --drop-file "$(fm_test_drop_file)")
    for run in 1 2 3; do
      run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
      expect_code 1 "$rc" "anchor-after-driver-$mode run $run: an anchor-only prior copy must not be closed over: $(cat "$FOREIGN_CASE/stderr")"
      assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "anchor-after-driver-$mode run $run: the driver must have been asked once and written one tar, and never again"
      kept_assert_lacks 'ship deliverable is not landed' "$FOREIGN_CASE/stderr" "anchor-after-driver-$mode run $run: the ordinary proof refused before the driver, so this is not the kept route's refusal"
      assert_grep 'a custody ref alone does not land it' "$FOREIGN_CASE/stderr" "anchor-after-driver-$mode run $run: the kept route's cause was not printed"
      assert_present "$(retained_record_path)" "anchor-after-driver-$mode run $run: the driver's answer was not recorded"
      assert_present "$FOREIGN_CASE/state/task-x1.meta" "anchor-after-driver-$mode run $run: the task record was removed"
      assert_present "$FOREIGN_COPY/work.txt" "anchor-after-driver-$mode run $run: the unlanded work was removed"
      assert_absent "$FOREIGN_CASE/treehouse.log" "anchor-after-driver-$mode run $run: the pool slot was returned"
    done
    FOREIGN_TEARDOWN_ARGS=()
  done
  pass "an anchor-only prior copy passes the ordinary proof, is refused by the kept route after the driver's one call and one tar with its answer recorded, and two retries, with and without --force, ask the driver nothing"
}

test_the_retained_record_states_the_disposition_facts() {
  local rc record
  make_retained_case retained-text enclosing
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-text: the close must succeed"
  record=$(retained_record_path)
  assert_grep "--execute-cleanup" "$record" "retained-text: the record does not say what the driver's --execute-cleanup does"
  assert_grep "writes another archive" "$record" "retained-text: the record does not say the driver writes another archive"
  assert_grep "teardown changes nothing in it" "$record" "retained-text: the record does not say teardown changes nothing in the copy"
  assert_grep "removing the copy depends on Vernant's driver" "$record" "retained-text: the record does not say who removes the copy"
  pass "the retained record states why the copy is kept, that teardown changes nothing in it, that the driver's --execute-cleanup writes another archive and that removing it depends on Vernant's driver"
}


# F-round probes, two real processes on one kept copy. The first teardown holds in
# the driver (the stand-in sleeps after it wrote its tar); the second starts while
# it is there. Whatever the second does, the driver is asked once and one tar exists.
# Two overlapping activations with a deterministic handshake: the first teardown's stand-in
# driver writes `entered` and waits for `release`, the second command starts only after
# `entered`, its attempt and output are recorded by the caller, and only then is `release`
# written. No wait here has a cut-off: a wait that runs long prints one slow-alarm line and
# keeps waiting (the first run dying ends the wait for `entered`, the second returning writes
# `release`).
# C2 (unchanged), closed end state: a retry of a task that closed around a kept copy says it is
# already closed, names the record, exits 0 and asks the driver nothing.
test_a_retry_of_a_closed_kept_copy_task_says_it_is_already_closed() {
  local rc
  make_retained_case retained-closed-retry enclosing
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-closed-retry: the close must succeed: $(cat "$FOREIGN_CASE/stderr")"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-closed-retry: a retry of a closed task must say so and succeed: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep 'already closed' "$FOREIGN_CASE/stdout" "retained-closed-retry: the retry did not say the task is already closed"
  assert_grep "$(retained_record_path)" "$FOREIGN_CASE/stdout" "retained-closed-retry: the retry did not name the record"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-closed-retry: the retry asked the driver"
  pass "a retry of a closed kept-copy task says it is already closed, names the record and asks the driver nothing"
}

# F8: a task record that is damaged rather than gone, one removed by hand after a refused close,
# and a pending backlog close are never reported as already closed; a completed close is.
test_a_damaged_or_unclosed_task_record_is_never_reported_as_already_closed() {
  local rc
  make_retained_case retained-closed-shape enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  : > "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "closed-shape: the close without a durable lease must refuse"
  assert_present "$(retained_record_path)" "closed-shape: the refused close wrote no retained record, so the case tests nothing"
  mv "$FOREIGN_CASE/state/task-x1.meta" "$FOREIGN_CASE/meta.saved"
  mkdir "$FOREIGN_CASE/state/task-x1.meta"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "closed-shape: a task record that is a directory must refuse"
  kept_assert_lacks 'already closed' "$FOREIGN_CASE/stdout" "closed-shape: a damaged task record was reported as already closed"
  rmdir "$FOREIGN_CASE/state/task-x1.meta"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "closed-shape: a record removed by hand after a refused close must refuse"
  kept_assert_lacks 'already closed' "$FOREIGN_CASE/stdout" "closed-shape: a refused close was reported as already closed once its record went"
  assert_equals in_flight "$(backlog_row_state "$FOREIGN_CASE")" "closed-shape: the backlog item moved"
  make_retained_case retained-closed-control enclosing
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "closed control: the close must succeed: $(grep -m 3 -E 'REFUSED|error' "$FOREIGN_CASE/stderr")"
  printf 'id=task-x1\n' > "$FOREIGN_CASE/state/task-x1.backlog-close"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  kept_assert_lacks 'already closed' "$FOREIGN_CASE/stdout" "closed control: a pending backlog close was reported as already closed"
  rm -f "$FOREIGN_CASE/state/task-x1.backlog-close"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "closed control: the retry of a closed task must succeed"
  assert_grep 'already closed' "$FOREIGN_CASE/stdout" "closed control: the retry of a closed task did not say it is already closed"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "closed control: the retry asked the driver"
  pass "a damaged task record, one removed after a refused close and a pending backlog close are never reported as already closed; a completed close is"
}

# C2 (post-driver): the copy's record cannot be written (its folder takes no new file): every
# run refuses before the driver with a refusal record in data/<task>/closeout-refused/, and once
# the folder can be written the next run asks once, closes and deletes the refusal record.
test_an_unwritable_retained_record_never_makes_an_unchanged_retry_ask_the_driver() {
  local rc dir run refused
  make_retained_case retained-unwritable-retry enclosing
  dir=$FOREIGN_CASE/data/copy-sweep/retained
  mkdir -p "$dir"
  chmod a-w "$dir"
  if [ "$(id -u)" = 0 ]; then chmod u+w "$dir"; pass "skipped as root"; return 0; fi
  refused=$FOREIGN_CASE/data/task-x1/closeout-refused/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')
  for run in 1 2 3; do
    run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
    expect_code 1 "$rc" "retained-unwritable-retry: run $run must refuse: $(cat "$FOREIGN_CASE/stderr")"
    assert_equals "0 0" "$(retained_call_count) $(retained_tar_count)" "retained-unwritable-retry: run $run asked the driver"
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-unwritable-retry: run $run removed the task record"
    assert_grep 'cause=' "$refused" "retained-unwritable-retry: run $run left no refusal record with its cause"
  done
  chmod u+w "$dir"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-unwritable-retry: once the record can be written the close must succeed: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-unwritable-retry: the close after the cause went asked more than once"
  assert_absent "$refused" "retained-unwritable-retry: the refusal record outlived its cause"
  pass "an unwritable retained record refuses every unchanged retry before the driver with a refusal record, and the close follows with one call once it is writable"
}

retained_overlap_run() {  # <label> <second-command...>: first run in the background
  local label=$1 first_pid releaser_pid n after
  shift
  rm -f "$FOREIGN_CASE/entered" "$FOREIGN_CASE/release"
  after=": > '$FOREIGN_CASE/entered'; n=0; until [ -e '$FOREIGN_CASE/release' ]; do sleep 0.1; n=\$((n + 1)); [ \"\$n\" -ne 300 ] || echo 'slow: the stand-in driver is still waiting for release' >&2; done"
  (
    env FM_TEARDOWN_VERNANT_PYTHON="$FOREIGN_CASE/vernant-python" FM_STUB_CLOSEOUT=retained \
      "FM_STUB_AFTER=$after" FM_HOME="$FOREIGN_CASE/home" \
      FM_ROOT_OVERRIDE="$FOREIGN_CASE/code-root" FM_STATE_OVERRIDE="$FOREIGN_CASE/state" \
      FM_DATA_OVERRIDE="$FOREIGN_CASE/data" FM_CONFIG_OVERRIDE="$FOREIGN_CASE/config" \
      NM_HOME="$FOREIGN_CASE/nm" PATH="$FOREIGN_CASE/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" \
      "$TEARDOWN" task-x1 > "$FOREIGN_CASE/stdout.first" 2> "$FOREIGN_CASE/stderr.first"
    echo $? > "$FOREIGN_CASE/rc.first"
  ) &
  first_pid=$!
  n=0
  until [ -f "$FOREIGN_CASE/entered" ]; do
    kill -0 "$first_pid" 2>/dev/null || break
    sleep 0.2
    n=$((n + 1))
    [ "$n" -ne 150 ] || echo "slow: $label: the first teardown has not entered the driver yet" >&2
  done
  [ -f "$FOREIGN_CASE/entered" ] || fail "$label: the first run ended without entering the driver"
  # The second activation either refuses at once or queues behind the first for a lock it
  # holds. A releaser writes `release` once the second is observed waiting (the lock monitor's
  # wait marker exists in the state folder); the second's own return writes it too.
  (
    n=0
    until [ -e "$FOREIGN_CASE/release" ]; do
      ls "$FOREIGN_CASE"/state/.lock-monitor.wait.* > /dev/null 2>&1 && break
      sleep 0.2
      n=$((n + 1))
      [ "$n" -ne 150 ] || echo "slow: $label: the second activation is not waiting yet" >&2
    done
    cat "$FOREIGN_CASE"/state/.lock-monitor.wait.* > "$FOREIGN_CASE/waiting-at-release.txt" 2>/dev/null || true
    : > "$FOREIGN_CASE/release"
  ) &
  releaser_pid=$!
  "$@" || true
  : > "$FOREIGN_CASE/release"
  wait "$releaser_pid" 2>/dev/null || true
  wait "$first_pid" 2>/dev/null || true
}

test_two_overlapping_teardowns_of_one_kept_copy_make_one_archive() {
  local rc
  make_retained_case retained-overlap-teardown enclosing
  retained_overlap_run retained-overlap-teardown run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  cp "$FOREIGN_CASE/stderr" "$FOREIGN_CASE/stderr.second"
  # The second activation queued behind the first (the lock monitor's wait marker was seen) or, on a
  # host whose lifecycle lock does not queue, was refused at once because another lifecycle action
  # holds the task; either way it never reached the driver while the first was in it. A second run
  # that did neither would have run beside the first, and the count below would not mean anything.
  if [ ! -s "$FOREIGN_CASE/waiting-at-release.txt" ]; then
    assert_grep "another lifecycle action is already running for task task-x1" "$FOREIGN_CASE/stderr.second" \
      "retained-overlap-teardown: the second teardown neither waited on the first one's lock nor was refused because of it: $(tail -3 "$FOREIGN_CASE/stderr.second")"
  fi
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-overlap-teardown: two overlapping teardowns made more than one driver call or tar (first rc $(cat "$FOREIGN_CASE/rc.first"), second rc $rc: $(tail -3 "$FOREIGN_CASE/stderr.second"))"
  pass "two overlapping teardowns of one kept copy ask the driver once and write one tar (first rc $(cat "$FOREIGN_CASE/rc.first"), second rc $rc; the second waited on: $(sed -n 2p "$FOREIGN_CASE/waiting-at-release.txt" 2>/dev/null | sed "s#$FOREIGN_CASE/##" | tr '\n' ' '))"
}

test_a_file_created_in_the_copy_while_the_driver_runs_is_not_closed_over() {
  local rc
  make_retained_case retained-late-file enclosing
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained "FM_STUB_AFTER=printf 'late\n' > '$FOREIGN_COPY/notes/late.dat'"
  expect_code 1 "$rc" "retained-late-file: a unique ignored file created during the driver call must not be closed over: $(cat "$FOREIGN_CASE/stderr")"
  assert_present "$FOREIGN_CASE/state/task-x1.meta" "retained-late-file: the task record was removed"
  assert_present "$FOREIGN_COPY/notes/late.dat" "retained-late-file: the late file is gone"
  assert_equals "late" "$(cat "$FOREIGN_COPY/notes/late.dat")" "retained-late-file: the late file changed"
  pass "a unique ignored file created in the copy while the driver runs refuses the close and stays in the copy"
}


test_an_aged_record_of_an_unchanged_kept_copy_still_asks_the_driver_nothing() {
  local rc record aged_at age
  # 400 days proves non-expiration across >1 year without duplicating the 4-run sandbox.
  age=400
  make_retained_case "retained-aged-$age" enclosing
  held_plain_get_slot "$FOREIGN_CASE"
  : > "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-aged-$age: run 1 must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
  record=$(retained_record_path)
  aged_at=$(date -u -v-"$age"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "$age days ago" +%Y-%m-%dT%H:%M:%SZ)
  sed "s/^recorded-at=.*/recorded-at=$aged_at/" "$record" > "$record.aged" && mv "$record.aged" "$record"
  find "$FOREIGN_CASE/data" -type f -exec touch -t "$(date -u -v-"$age"d +%Y%m%d%H%M 2>/dev/null || date -u -d "$age days ago" +%Y%m%d%H%M)" {} +
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 1 "$rc" "retained-aged-$age: the aged run must refuse for the lease: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-aged-$age: an aged record asked the driver again"
  rm -f "$FOREIGN_CASE/no-lease-command"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-aged-$age: the aged record must still close the task: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-aged-$age: the closing run asked the driver again"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-aged-$age: a run after the close asked the driver"
  pass "a record 400 days old (its time fields and every file time) of an unchanged kept copy still asks the driver nothing, before and after the close"
}

teardown_test_cases=(
test_a_retry_of_a_closed_kept_copy_task_says_it_is_already_closed
test_a_damaged_or_unclosed_task_record_is_never_reported_as_already_closed
test_an_unwritable_retained_record_never_makes_an_unchanged_retry_ask_the_driver
test_a_landed_task_closes_around_an_own_copy_the_driver_keeps
test_a_retry_of_an_unchanged_kept_copy_asks_the_driver_nothing
test_a_changed_kept_copy_is_assessed_afresh
test_a_kept_copy_in_a_slot_a_peer_works_in_refuses_and_its_retry_asks_the_driver_nothing
test_every_other_state_of_an_own_copy_the_driver_keeps_still_refuses
test_a_stable_refusal_after_the_driver_asks_the_driver_nothing_on_retry
test_a_kept_copy_whose_cause_went_closes_from_its_record_without_the_driver
test_a_kept_copy_with_only_claude_files_closes_when_its_preserve_is_on_another_filesystem
test_the_preserve_and_the_archives_survive_the_close_and_every_later_run
test_the_default_driver_interpreter_and_the_override_close_the_same_way
test_the_first_teardown_of_a_copy_that_already_holds_tars_asks_the_driver_once
test_a_head_only_change_of_a_kept_copy_asks_the_driver_exactly_once_more
test_a_changed_payload_is_archived_once_per_change_and_never_again_while_unchanged
test_a_replaced_creation_lock_of_a_kept_copy_asks_the_driver_once_more
test_the_kept_route_refuses_an_anchored_but_unlanded_commit_and_an_untracked_claude_file
test_an_anchor_only_prior_copy_passes_the_ordinary_proof_and_is_refused_by_the_kept_route_after_the_driver
test_the_retained_record_states_the_disposition_facts
test_two_overlapping_teardowns_of_one_kept_copy_make_one_archive
test_a_file_created_in_the_copy_while_the_driver_runs_is_not_closed_over
test_an_aged_record_of_an_unchanged_kept_copy_still_asks_the_driver_nothing
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
