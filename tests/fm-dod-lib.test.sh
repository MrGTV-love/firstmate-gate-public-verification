#!/usr/bin/env bash
# Behavior tests for bin/fm-dod-lib.sh's named-head reachability gate on ship
# done: acceptance (issue 4768). The gate must test the commit the worker names,
# not merely that some remote-tracking branch exists or moved.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-lib)
fm_git_identity fmtest fmtest@example.invalid

accept_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta>]
  fm_dod_accept_ship_done "$@"
}

write_merge_marker() {  # <state> <id> <provider> <host> <path> <number>
  printf '%s\n' fm-pr-poll-merge-notified-v1 "$3" "$4" "$5" "$6" > "$1/$2.pr-poll-merge-notified"
  chmod 600 "$1/$2.pr-poll-merge-notified"
}



test_scout_done_is_not_gated() {
  local repo wt
  repo="$TMP_ROOT/scout-repo"
  wt="$TMP_ROOT/scout-wt"
  fm_git_worktree "$repo" "$wt" fm/scout
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  accept_done scout no-mistakes "$wt" "$repo" 'done: report written' \
    || fail "scout done: must not require named-head reachability outside the copy"
  pass "scout done: is not gated"
}

test_unpushed_ship_done_is_refused() {
  local repo wt sha reason rc
  repo="$TMP_ROOT/unpushed-repo"
  wt="$TMP_ROOT/unpushed-wt"
  fm_git_worktree "$repo" "$wt" fm/unpushed
  git -C "$wt" commit -q --allow-empty -m 'fix only in the worktree'
  sha=$(git -C "$wt" rev-parse HEAD)
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/1 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "unpushed ship done: was accepted (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "unpushed refusal did not name the commit: $reason" ;;
  esac
  pass "unpushed ship done: is refused"
}

test_remote_containing_named_head_is_accepted() {
  local repo wt sha
  repo="$TMP_ROOT/pushed-repo"
  wt="$TMP_ROOT/pushed-wt"
  fm_git_worktree "$repo" "$wt" fm/pushed
  git -C "$wt" commit -q --allow-empty -m 'fix on the branch'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/fm/pushed "$sha"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/2 checks green" \
    || fail "named head on a remote-tracking ref was refused"
  pass "named head on a remote-tracking ref is accepted"
}

test_moved_branch_without_named_head_is_refused() {
  local repo wt main_sha fix_sha reason rc
  repo="$TMP_ROOT/moved-repo"
  wt="$TMP_ROOT/moved-wt"
  fm_git_worktree "$repo" "$wt" fm/moved
  main_sha=$(git -C "$repo" rev-parse main)
  git -C "$wt" commit -q --allow-empty -m 'the actual fix'
  fix_sha=$(git -C "$wt" rev-parse HEAD)
  # The fork branch exists and moved, but only to a merge of the default
  # branch: reachability of that branch is not reachability of the named head.
  git -C "$wt" update-ref refs/remotes/origin/fm/moved "$main_sha"
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/3 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "moved remote branch without the named head was accepted"
  case "$reason" in
    *"named head $fix_sha is unreachable outside the worker copy") ;;
    *) fail "moved-branch refusal did not name the fix commit: $reason" ;;
  esac
  pass "a moved remote branch that lacks the named head is refused"
}

test_no_mistakes_prevalidation_done_is_not_gated() {
  local repo wt
  repo="$TMP_ROOT/preval-repo"
  wt="$TMP_ROOT/preval-wt"
  fm_git_worktree "$repo" "$wt" fm/preval
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  accept_done ship no-mistakes "$wt" "$repo" 'done: implementation complete' \
    || fail "no-mistakes pre-validation done: must not require named-head reachability"
  pass "no-mistakes pre-validation done: is not gated"
}

test_local_only_linked_branch_is_accepted() {
  local repo wt
  repo="$TMP_ROOT/local-repo"
  wt="$TMP_ROOT/local-wt"
  fm_git_worktree "$repo" "$wt" fm/local
  git -C "$wt" commit -q --allow-empty -m 'local-only work'
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/local" \
    || fail "local-only named branch in a linked worktree was refused"
  pass "local-only linked named branch is reachable from the project clone"
}

test_local_only_detached_head_is_refused() {
  local repo wt sha rc
  repo="$TMP_ROOT/detach-repo"
  wt="$TMP_ROOT/detach-wt"
  fm_git_worktree "$repo" "$wt" fm/detach
  git -C "$wt" commit -q --allow-empty -m 'detached only'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q --detach HEAD
  git -C "$wt" branch -q -D fm/detach
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/detach" >/dev/null \
    && fail "detached local-only head whose branch was deleted was accepted"
  rc=0
  accept_done ship local-only "$wt" "$repo" "done: implementation complete" >/dev/null || rc=$?
  [ "$rc" -eq 1 ] || fail "detached local-only HEAD was accepted as done"
  pass "local-only detached HEAD only in the disposable copy is refused"
}

test_standalone_local_only_needs_project_ref() {
  local repo wt sha
  repo="$TMP_ROOT/stand-project"
  wt="$TMP_ROOT/stand-copy"
  fm_git_init_commit "$repo"
  git clone --quiet "$repo" "$wt"
  git -C "$wt" checkout -q -b fm/stand
  git -C "$wt" commit -q --allow-empty -m 'only in the standalone copy'
  sha=$(git -C "$wt" rev-parse HEAD)
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/stand" >/dev/null \
    && fail "standalone local-only copy was accepted without the named head in the project clone"
  git -C "$repo" fetch -q "$wt" "fm/stand:fm/stand"
  [ "$(git -C "$repo" rev-parse fm/stand)" = "$sha" ] \
    || fail "project clone did not gain the named head"
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/stand" \
    || fail "standalone local-only named head present in the project clone was refused"
  pass "standalone local-only done: requires the named head in the project clone"
}

test_free_text_sha_is_not_the_named_head() {
  local repo wt old new reason rc
  repo="$TMP_ROOT/hex-repo"
  wt="$TMP_ROOT/hex-wt"
  fm_git_worktree "$repo" "$wt" fm/hex
  old=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/main "$old"
  git -C "$wt" commit -q --allow-empty -m 'actual fix'
  new=$(git -C "$wt" rev-parse HEAD)
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: reverted $old and fixed the retry")
  rc=$?
  [ "$rc" -eq 1 ] || fail "free-text SHA on origin/main made an unpushed HEAD accept"
  case "$reason" in
    *"named head $new is unreachable outside the worker copy") ;;
    *) fail "free-text SHA scan still selected the old commit: $reason" ;;
  esac
  pass "a 40-hex token in the note is not the named head"
}

test_recorded_merged_pr_is_landed_after_prune() {
  local repo wt meta state
  repo="$TMP_ROOT/merged-repo"
  wt="$TMP_ROOT/merged-wt"
  state="$TMP_ROOT/merged-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/merged
  git -C "$wt" commit -q --allow-empty -m 'fix, squash-merged and branch pruned'
  meta="$state/merged.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/7\n' \
    "$wt" "$repo" > "$meta"
  write_merge_marker "$state" merged github github.com o/r 7
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/7" "$state" merged "$meta" \
    || fail "recorded merged PR was refused after its remote-tracking ref was pruned"
  pass "a recorded merged PR satisfies the gate after prune"
}

test_merge_marker_binds_to_the_named_pr() {
  local repo wt meta state reason rc sha
  repo="$TMP_ROOT/bind-repo"
  wt="$TMP_ROOT/bind-wt"
  state="$TMP_ROOT/bind-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/bind
  git -C "$wt" commit -q --allow-empty -m 'second PR head, never pushed'
  sha=$(git -C "$wt" rev-parse HEAD)
  meta="$state/bind.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/7\n' \
    "$wt" "$repo" > "$meta"
  write_merge_marker "$state" bind github github.com o/r 7
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/9" "$state" bind "$meta")
  rc=$?
  [ "$rc" -eq 1 ] || fail "merge of recorded PR 7 accepted an unpushed done naming PR 9"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "PR 9 refusal did not name the unpushed head: $reason" ;;
  esac
  write_merge_marker "$state" bind github github.com other/r 7
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/7" "$state" bind "$meta" >/dev/null \
    && fail "merge marker for another repository's PR 7 was accepted"
  pass "the merged-PR short-circuit applies only to the recorded PR the done line names"
}

test_forge_recorded_head_is_accepted_without_local_object() {
  local repo wt meta state forge_head reason rc
  repo="$TMP_ROOT/forge-repo"
  wt="$TMP_ROOT/forge-wt"
  state="$TMP_ROOT/forge-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/forge
  git -C "$wt" commit -q --allow-empty -m 'worker head, not pushed from this copy'
  # The pipeline's own commit: on the forge and in the gate repo, never
  # fetched into the worker clone.
  forge_head=0123456789abcdef0123456789abcdef01234567
  meta="$state/forge.meta"
  printf 'kind=ship\nmode=no-mistakes\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/5\npr_head=%s\n' \
    "$wt" "$repo" "$forge_head" > "$meta"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://github.com/o/r/pull/5 checks green" \
    "$state" forge "$meta" \
    || fail "forge-recorded pr_head the worker clone never fetched was refused"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://github.com/o/r/pull/6 checks green" \
    "$state" forge "$meta" >/dev/null \
    && fail "pr_head recorded for PR 5 was accepted for a done naming PR 6"

  # An actually merged PR whose worker copy is gone allows landed cleanup.
  write_merge_marker "$state" forge github github.com o/r 5
  reason=$(accept_done ship no-mistakes "$TMP_ROOT/forge-wt-gone" "$repo" \
    "done: PR https://github.com/o/r/pull/5 checks green" "$state" forge "$meta"); rc=$?
  [ "$rc" -eq 0 ] || fail "an actually merged PR with a missing copy must allow landed cleanup: $reason"
  pass "a forge-recorded head for the named PR is accepted without a local object, and a merged PR's missing copy allows cleanup"
}

# A recorded Gerrit pr= is publication proof a direct-PR task may use without a
# forge read, but it never certifies a no-mistakes task's task-bound validation;
# an unrecorded change still refuses when the forge read is skipped.
test_gerrit_no_forge_keeps_publication_and_validation_distinct() {
  local repo wt state meta reason rc url
  repo="$TMP_ROOT/gerrit-noforge-repo"
  wt="$TMP_ROOT/gerrit-noforge-wt"
  state="$TMP_ROOT/gerrit-noforge-state"
  mkdir -p "$state" "$TMP_ROOT/noforge-bin"
  fm_git_worktree "$repo" "$wt" fm/gerrit
  cat > "$TMP_ROOT/noforge-bin/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "axi status" ] || exit 2
printf '%s\n' "${FM_TEST_NM_STATUS:-}"
SH
  chmod +x "$TMP_ROOT/noforge-bin/no-mistakes"
  url=https://review.example.com/c/proj/+/41
  meta="$state/gerrit.meta"

  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=%s\n' "$wt" "$repo" "$url" > "$meta"
  FM_CREW_STATE_NO_FORGE=1 accept_done ship direct-PR "$wt" "$repo" \
    "done: PR $url published for review" "$state" gerrit "$meta" \
    || fail "a recorded Gerrit publication must satisfy a direct-PR done without a forge read"

  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\n' "$wt" "$repo" > "$meta"
  reason=$(FM_CREW_STATE_NO_FORGE=1 accept_done ship direct-PR "$wt" "$repo" \
    "done: PR $url published for review" "$state" gerrit "$meta"); rc=$?
  [ "$rc" -eq 1 ] || fail "an unrecorded Gerrit change passed while the forge read was skipped"
  case "$reason" in
    *"forge read skipped"*) ;;
    *) fail "the unrecorded Gerrit refusal did not name the skipped forge read: $reason" ;;
  esac
  pass "a recorded Gerrit change is publication proof, and an unrecorded one refuses when the forge read is skipped"
}

# A direct-PR worker pushes from its own copy: a commit made after the PR's
# recorded head, never pushed, is the named head and is refused.
test_direct_pr_recorded_head_does_not_cover_unpushed_commit() {
  local repo wt meta state pushed later reason rc
  repo="$TMP_ROOT/postopen-repo"
  wt="$TMP_ROOT/postopen-wt"
  state="$TMP_ROOT/postopen-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/postopen
  git -C "$wt" commit -q --allow-empty -m 'pushed when the PR opened'
  pushed=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/fm/postopen "$pushed"
  git -C "$wt" commit -q --allow-empty -m 'the fix, only in the worktree'
  later=$(git -C "$wt" rev-parse HEAD)
  meta="$state/postopen.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/5\npr_head=%s\n' \
    "$wt" "$repo" "$pushed" > "$meta"
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/5" "$state" postopen "$meta")
  rc=$?
  [ "$rc" -eq 1 ] || fail "direct-PR recorded pr_head accepted an unpushed later commit"
  case "$reason" in
    *"named head $later is unreachable outside the worker copy") ;;
    *) fail "direct-PR refusal did not name the unpushed commit: $reason" ;;
  esac
  pass "a direct-PR recorded head does not cover a later unpushed commit"
}

test_ci_ready_requires_pr_reference() {
  local note
  for note in \
    'paused: PROD deploy watch, checks green on TEST' \
    'paused: checks green on TEST, PROPERTIES watch' \
    'PR checks green' \
    'PR #12 checks pending' \
    'PR https://review.example.org/c/team/project/+/123 checks pending' \
    'https://review.example.org/c/team/project/+/not-a-number checks green'; do
    if fm_dod_note_reports_ci_ready "$note"; then
      fail "non-CI-ready note accepted: $note"
    fi
  done
  for note in \
    'PR https://github.com/o/r/pull/5 checks green' \
    'checks green: https://github.com/o/r/pull/5' \
    'PR #12 checks green' \
    'checks green: PR#12' \
    'https://gitlab.com/o/r/-/merge_requests/5 checks green' \
    'https://git.example.org/team/repo/pulls/12 checks green' \
    'PR https://review.example.org/c/project/+/123 checks green' \
    'checks green: https://review.example.org/c/team/project/+/456'; do
    fm_dod_note_reports_ci_ready "$note" \
      || fail "CI-ready PR reference rejected: $note"
  done
  pass "CI-ready notes require checks green and an actual PR reference"
}

test_ci_ready_variants_are_gated() {
  local repo wt line rc
  repo="$TMP_ROOT/variant-repo"
  wt="$TMP_ROOT/variant-wt"
  fm_git_worktree "$repo" "$wt" fm/variant
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  for line in \
    'done: PR https://github.com/o/r/pull/5 checks green, risk low' \
    'done: PR https://github.com/o/r/pull/5 - checks green' \
    'done: PR https://github.com/o/r/pull/5 checks green.' \
    'done: PR https://github.com/o/r/pull/5 (checks green)'; do
    rc=0
    accept_done ship no-mistakes "$wt" "$repo" "$line" >/dev/null || rc=$?
    [ "$rc" -eq 1 ] || fail "no-mistakes CI-ready variant skipped the gate: $line"
  done
  pass "no-mistakes CI-ready done: with extra text is gated"
}

test_keyed_and_spaced_done_lines_are_gated() {
  local repo wt line mode rc
  repo="$TMP_ROOT/keyed-repo"
  wt="$TMP_ROOT/keyed-wt"
  fm_git_worktree "$repo" "$wt" fm/keyed
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  for line in \
    'no-mistakes|done [key=fix]: PR https://github.com/o/r/pull/5 checks green' \
    'no-mistakes|done : PR https://github.com/o/r/pull/5 checks green' \
    'direct-PR|done [key=fix]: PR https://github.com/o/r/pull/5' \
    'direct-PR|done: [key=fix] PR https://github.com/o/r/pull/5'; do
    mode=${line%%|*}
    rc=0
    accept_done ship "$mode" "$wt" "$repo" "${line#*|}" >/dev/null || rc=$?
    [ "$rc" -eq 1 ] || fail "$mode done line skipped the gate: ${line#*|}"
  done
  pass "keyed and spaced ship done: lines are gated"
}

test_non_done_lines_are_not_gated() {
  local repo wt
  repo="$TMP_ROOT/nongate-repo"
  wt="$TMP_ROOT/nongate-wt"
  fm_git_worktree "$repo" "$wt" fm/nongate
  git -C "$wt" commit -q --allow-empty -m 'unpushed'
  accept_done ship no-mistakes "$wt" "$repo" 'working: still implementing' \
    || fail "working: line was gated"
  accept_done ship no-mistakes "$wt" "$repo" 'blocked: waiting on a credential' \
    || fail "blocked: line was gated"
  pass "non-done lines are not gated"
}

# Issue 3608: a legacy `# Task` body's provenance marker must be read the way
# bin/fm-brief-heading-lib.sh reads headings - outside fenced blocks and never
# from an indented example - or a fenced `Captain:` sample becomes the ship
# contract's intent while the real ask is dropped.
test_fenced_and_indented_captain_lines_are_not_intent() {
  local home id meta out status words
  home="$TMP_ROOT/fenced-home"
  mkdir -p "$home/state" "$home/data"
  words=$(fm_brief_marked_captain_words 'Investigate the promotion gate.

```markdown
Captain: This fenced example must not become intent.
[captain] Neither must this one.
```

~~~
Captain: Nor this tilde-fenced one.
~~~

    Captain: An indented example is not the ask either.
	[captain] Nor a tab-indented one.
Keep this Firstmate constraint out of captain intent.')
  assert_equals "" "$words" "fenced or indented Captain lines were extracted as authorized intent"

  words=$(fm_brief_marked_captain_words '```
Captain: fenced example
```
  [captain] Preserve the real ask after the fence closes.
````
Captain: a longer fence that a shorter closer must not end
```
Captain: still fenced
````')
  assert_equals "Preserve the real ask after the fence closes." "$words" \
    "the marker after a closed fence, or inside a longer fence, was misread"

  id=promote-fenced-captain
  meta="$home/state/$id.meta"
  printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$meta"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<'EOF'
# Task
Investigate the promotion gate.

```markdown
Captain: This fenced example must not become intent.
```

    Captain: An indented example is not the ask either.

# Setup
This is a SCOUT task: the deliverable is a written report, not a PR.
EOF
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode direct-PR --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "promotion whose only Captain lines are fenced or indented examples should fail"
  assert_contains "$out" "has no provenance-marked Captain's intent" \
    "fenced-example promotion did not refuse like an unmarked legacy brief"
  assert_absent "$home/data/$id/ship-instructions.md" \
    "fenced-example promotion published a fenced sample as captain intent"
  assert_grep 'kind=scout' "$meta" "fenced-example promotion changed the task record"
  pass "fenced and indented Captain lines are not authorized intent"
}

# The draft check the DoD hands a worker must be the gh-axi path that rule 3 of
# every ship brief requires for GitHub operations, never raw gh (issue 5325).
test_pr_based_dod_draft_check_uses_gh_axi() {
  local mode out
  for mode in direct-PR no-mistakes; do
    out="$TMP_ROOT/dod-$mode.md"
    fm_dod_block "$mode" dod-draft-task fm/dod-draft-task none '' '' "$TMP_ROOT/dod-draft-task/brief.md" > "$out"
    assert_no_grep 'gh pr view' "$out" "$mode: DoD must not document a raw gh draft check"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`' "$out" \
      "$mode: DoD must read the draft state through gh-axi"
  done
  pass "PR-based DoD draft check uses gh-axi"
}

# A scout spawned on a named base keeps that base through promotion: the ship
# instructions start from it and the PR targets it; local-only cannot carry it.
# A task owns several PRs only on positive evidence in its own records: a
# recorded pr= or a landed merge that is another PR, or a ready report naming
# another PR of the same project. Anything absent, malformed, or about the same
# PR is a single-PR task, which the merge guard judges on its copy's HEAD.
test_task_owns_several_prs_only_on_positive_evidence() {
  local state meta url=https://github.com/o/r/pull/10 other=https://github.com/o/r/pull/11
  state="$TMP_ROOT/several-prs-state"
  mkdir -p "$state"
  meta="$state/t.meta"
  fm_write_meta "$meta" 'kind=ship' 'mode=direct-PR'

  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a task with no other PR on record was read as owning several"
  fm_dod_task_owns_several_prs "$state" t "$state/absent.meta" "$url" \
    && fail "an absent meta was read as owning several"

  fm_write_meta "$meta" 'kind=ship' 'mode=direct-PR' "pr=$url"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a recorded pr= that is the named PR was read as owning several"
  printf 'done [at=1]: PR %s checks green\n' "$url" > "$state/t.status"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a ready report for the named PR alone was read as owning several"

  fm_write_meta "$meta" 'kind=ship' 'mode=direct-PR' "pr=$other"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    || fail "a recorded pr= that is another PR was not read as owning several"

  fm_write_meta "$meta" 'kind=ship' 'mode=direct-PR' "pr=$url"
  write_merge_marker "$state" t github github.com o/r 11
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    || fail "a landed merge of another PR was not read as owning several"
  write_merge_marker "$state" t github github.com o/r 10
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a landed merge of the named PR was read as owning several"
  printf 'not-a-marker\ngithub\ngithub.com\no/r\n11\n' > "$state/t.pr-poll-merge-notified"
  chmod 600 "$state/t.pr-poll-merge-notified"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a malformed merge marker was read as owning several"
  rm -f "$state/t.pr-poll-merge-notified"

  printf 'done [at=2]: PR %s checks green\n' "$other" >> "$state/t.status"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    || fail "a ready report naming another PR was not read as owning several"

  # Prose that merely mentions a PR, another project's PR, and a non-ready
  # verb are not ready reports for another PR of this project.
  printf 'done [at=1]: PR %s checks green\n' "$url" > "$state/t.status"
  {
    printf 'working [at=2]: PR %s is the sibling to rebase on\n' "$other"
    printf 'done [at=3]: PR https://github.com/o/elsewhere/pull/11 checks green\n'
    printf 'done [at=4]: see https://github.com/o/r/pull/11 for context\n'
  } >> "$state/t.status"
  fm_dod_task_owns_several_prs "$state" t "$meta" "$url" \
    && fail "a mention, another project's PR, or a non-ready line was read as owning several"
  pass "a task owns several PRs only on positive evidence in its own records"
}

test_promotion_keeps_the_recorded_base_branch() {
  local home id meta out status mode
  home="$TMP_ROOT/promote-base-home"
  for mode in direct-PR local-only; do
    id="promote-base-$mode"
    meta="$home/state/$id.meta"
    mkdir -p "$home/state" "$home/data/$id"
    printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\nbase_branch=feature/hub\n' "$id" > "$meta"
    cat > "$home/data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Fix the hub bug.

## Firstmate spec
Reproduce it first.

# Setup
You are in a disposable git worktree of proj, at a detached HEAD on a clean copy of its base branch.
Base branch: feature/hub
EOF
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode "$mode" --yolo off 2>&1)
    status=$?
    if [ "$mode" = direct-PR ]; then
      expect_code 0 "$status" "promoting a scout with a recorded base should succeed"$'\n'"$out"
      # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
      assert_grep 'Return to a clean copy of the base branch `feature/hub`' "$home/data/$id/ship-instructions.md" \
        "promotion did not start the ship from the recorded base"
      # shellcheck disable=SC2016
      assert_grep 'against the base branch `feature/hub`' "$home/data/$id/ship-instructions.md" \
        "promotion did not target the PR at the recorded base"
      assert_grep 'base_branch=feature/hub' "$meta" "promotion dropped the recorded base"
    else
      [ "$status" -ne 0 ] || fail "promoting a based scout to local-only should be refused"
      assert_contains "$out" "mode=local-only" "the local-only promotion refusal did not explain itself"
      assert_grep 'kind=scout' "$meta" "a refused promotion changed the task record"
    fi
  done
  pass "promotion keeps a scout's recorded base branch and refuses local-only for it"
}

# A half-filled brief costs one refusal, not one round trip per problem: the
# dispatch verdict prints every leftover Task body and every contract problem in
# one pass, one line each.
test_dispatch_verdict_lists_all_problems_in_one_pass() {
  local brief contract out rc token
  brief="$TMP_ROOT/dispatch-half-filled/brief.md"
  contract="$TMP_ROOT/dispatch-half-filled/contract.md"
  mkdir -p "$TMP_ROOT/dispatch-half-filled"
  fm_test_brief "$brief" <<'EOF'
# Task
## Captain's intent
{TASK}
### Context

## Firstmate spec
{FIRSTMATE_SPEC}
### Out of scope
- Preserve the existing renderer.
EOF
  sed -e 's/^\(- \*\*C2\*\* .*\) \*(mandatory)\*$/\1/' -e 's/^- Exit and basis: .*/- Exit and basis: pending/' \
    "$contract" > "$contract.new" && mv "$contract.new" "$contract"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a half-filled brief was reported dispatchable"
  for token in '{TASK}' '{FIRSTMATE_SPEC}' 'criterion C2 has no tier' 'its Exit is pending'; do
    printf '%s\n' "$out" | grep -qF -- "$token" || fail "the dispatch verdict omitted $token: $out"
  done
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 4 ] \
    || fail "the dispatch verdict did not print exactly one line per problem: $out"
  pass "the dispatch verdict lists every leftover Task body and contract problem in one pass"
}

# A filled brief with an adopted contract is dispatchable: no output, exit 1.
test_dispatch_verdict_passes_a_filled_brief() {
  local brief out rc
  brief="$TMP_ROOT/dispatch-filled/brief.md"
  mkdir -p "$TMP_ROOT/dispatch-filled"
  fm_test_brief "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
Print one complete list and the repair.
EOF
  out=$(fm_brief_dispatch_problems "$brief" ship); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a filled brief with an adopted contract did not pass the dispatch verdict: $out"
  pass "a filled brief with an adopted contract passes the dispatch verdict with no output"
}

# The exclusion list is specification, not build instructions: an answer under
# it must never stand in for a Firstmate spec that says nothing.
test_exclusion_list_does_not_satisfy_an_empty_firstmate_spec() {
  local brief
  brief="$TMP_ROOT/spec-content.md"
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec

### Out of scope
None.
EOF
  if fm_brief_task_content_valid "$brief"; then
    fail "an empty Firstmate spec passed because the exclusion list held None."
  fi
  local needs
  for needs in '[]' '["semantic-search"]'; do
    cat > "$brief" <<EOF
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
Egress needs: $needs

### Out of scope
None.
EOF
    if fm_brief_task_content_valid "$brief"; then
      fail "egress authorization metadata satisfied an otherwise empty Firstmate spec"
    fi
  done
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
Egress needs: []
Print one complete list and the repair.

### Out of scope
None.
EOF
  fm_brief_task_content_valid "$brief" || fail "a filled Firstmate spec with egress metadata and a stated exclusion list was refused"
  pass "the exclusion list does not satisfy an empty Firstmate spec"
}

# The exclusion list ends where the reader of that list ends it, so a later spec
# subsection, or a fenced example of the heading, still counts as the spec.
test_spec_content_survives_the_exclusion_list() {
  local brief
  brief="$TMP_ROOT/spec-after-exclusions.md"
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
### Out of scope
None.

### Approach
Edit bin/x.sh.
EOF
  fm_brief_task_content_valid "$brief" \
    || fail "a spec subsection after the exclusion list was dropped from the Firstmate spec"
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
Egress needs: []
```
### Out of scope
Egress needs: ["semantic-search"]
```
Print one complete list and the repair.
EOF
  fm_brief_task_content_valid "$brief" \
    || fail "a fenced exclusion heading hid the Firstmate spec after it"
  local instructions
  instructions=$(fm_brief_spec_instructions "$brief")
  assert_contains "$instructions" 'Egress needs: ["semantic-search"]' 'a fenced metadata example was removed from build instructions'
  assert_not_contains "$instructions" 'Egress needs: []' 'unfenced authorization metadata remained build instructions'
  printf '  Egress needs: ["web"]\n' >> "$brief"
  instructions=$(fm_brief_spec_instructions "$brief")
  assert_contains "$instructions" '  Egress needs: ["web"]' 'an indented directive was hidden as metadata the grant reader refuses'
  pass "spec content survives the exclusion list"
}

# A relaunch re-checks only the Task bodies: the contract was accepted at the
# fresh spawn and is never re-litigated.
test_dispatch_verdict_task_only_skips_the_definition_of_done() {
  local brief out rc
  brief="$TMP_ROOT/dispatch-task-only/brief.md"
  mkdir -p "$TMP_ROOT/dispatch-task-only"
  fm_test_brief "$brief" <<'EOF'
# Task
## Captain's intent
Fix the dispatch refusal.

## Firstmate spec
Print one complete list and the repair.
EOF
  rm "$TMP_ROOT/dispatch-task-only/contract.md"
  out=$(fm_brief_dispatch_problems "$brief" task-only); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] \
    || fail "the task-only dispatch scope re-litigated the contract: $out"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a brief whose contract is gone was reported dispatchable"
  pass "the task-only dispatch scope skips the contract and the full scope checks it"
}

# Promotion keeps its existing scope: it lists both leftover Task bodies in one
# refusal, keeps its scout-versus-ship spec sentence, and prints the repair.
test_promotion_refusal_lists_every_task_problem_in_one_pass() {
  local home id meta brief out status token
  home="$TMP_ROOT/promote-refusal-home"
  id="promote-refusal-wp1"
  meta="$home/state/$id.meta"
  mkdir -p "$home/state" "$home/data/$id"
  printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$meta"
  brief="$home/data/$id/brief.md"
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
{TASK}

## Firstmate spec
{FIRSTMATE_SPEC}
EOF
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" \
    "$id" --mode direct-PR --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "an unfilled scout brief must not promote"
  for token in '{TASK}' '{FIRSTMATE_SPEC}'; do
    assert_contains "$out" "still holds $token" "promotion did not list $token"
  done
  assert_contains "$out" "  ## Captain's intent still holds {TASK}" "promotion indented the intent problem differently"
  assert_contains "$out" "  ## Firstmate spec still holds {FIRSTMATE_SPEC}" "promotion indented the spec problem differently"
  assert_contains "$out" "preserve the original ask in ## Captain's intent and fill the scout-time ## Firstmate spec; promotion generates a separate ship-time spec" \
    "promotion lost its scout-versus-ship spec boundary"
  assert_contains "$out" "error: repair: edit $brief and replace {TASK} in ## Captain's intent and {FIRSTMATE_SPEC} in ## Firstmate spec before promotion" \
    "promotion did not print the runnable repair"
  assert_grep 'kind=scout' "$meta" "a refused promotion changed the task record"
  pass "promotion lists every Task placeholder in one refusal with its scout-time boundary and the repair"
}

test_scout_done_is_not_gated
test_unpushed_ship_done_is_refused
test_no_mistakes_prevalidation_done_is_not_gated
test_remote_containing_named_head_is_accepted
test_moved_branch_without_named_head_is_refused
test_free_text_sha_is_not_the_named_head
test_recorded_merged_pr_is_landed_after_prune
test_merge_marker_binds_to_the_named_pr
test_forge_recorded_head_is_accepted_without_local_object
test_gerrit_no_forge_keeps_publication_and_validation_distinct
test_direct_pr_recorded_head_does_not_cover_unpushed_commit
test_ci_ready_requires_pr_reference
test_ci_ready_variants_are_gated
test_keyed_and_spaced_done_lines_are_gated
test_local_only_linked_branch_is_accepted
test_local_only_detached_head_is_refused
test_standalone_local_only_needs_project_ref
test_non_done_lines_are_not_gated
test_fenced_and_indented_captain_lines_are_not_intent
test_pr_based_dod_draft_check_uses_gh_axi
test_task_owns_several_prs_only_on_positive_evidence
test_promotion_keeps_the_recorded_base_branch
test_dispatch_verdict_lists_all_problems_in_one_pass
test_dispatch_verdict_passes_a_filled_brief
test_exclusion_list_does_not_satisfy_an_empty_firstmate_spec
test_spec_content_survives_the_exclusion_list
test_dispatch_verdict_task_only_skips_the_definition_of_done
test_promotion_refusal_lists_every_task_problem_in_one_pass

# The launch role is the generated text a worker receives. It must keep the
# skill name, so a session that registers the skill loads it by name, and must
# name the skill file as the fallback for a session where the name does not
# resolve.
test_worker_role_names_skill_and_fallback_file() {
  local role_file path
  role_file="$TMP_ROOT/worker-role.txt"
  path="$ROOT/.agents/skills/firstmate-coding-guidelines/SKILL.md"
  [ -f "$path" ] || fail "Firstmate skill file is missing at $path"
  fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$ROOT" >"$role_file"
  assert_grep "\`CONTRIBUTING.md\` and \`firstmate-coding-guidelines\` for Firstmate changes" "$role_file" \
    "worker role did not name the skill"
  assert_grep "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`$path\` instead." "$role_file" \
    "worker role did not name the skill file as the fallback"
  assert_no_grep "Skill tool cannot resolve" "$role_file" \
    "worker role claims the Skill tool never resolves the skill"
  assert_grep "open the file your brief's \`Reviewed task record:\` line names, and the acceptance contract pinned on the \`contract=\` line of that task's \`state/<id>.meta\` record, else the one its brief's \`contract=\` line names" "$role_file" \
    "worker role lost the named review record route"
  assert_grep "grade against those criteria" "$role_file" "worker role no longer grades against the named record"
  assert_grep "When the line reads \`Reviewed task record: none\`, the work has no task record and your own contract carries the criteria." "$role_file" \
    "worker role lost the none route"
  pass "worker role names the skill, its fallback skill file and the review record routing"
}

# This fork never had a forge=external implementation in bin/fm-dod-lib.sh.
# Merges a5f1fa1ef and 9f16517ff imported upstream's external-forge tests
# without their implementation, and revert 992ed7d6d removed only
# docs/external-review-forge.md, so an external forge is refused before
# rendering or publishing instructions.
test_external_forge_direct_pr_is_refused() {
  local rc=0 out="$TMP_ROOT/external-forge.out" err="$TMP_ROOT/external-forge.err"
  fm_forge_valid_for_mode external direct-PR test >"$out" 2>"$err" || rc=$?
  [ "$rc" -eq 1 ] || fail "unsupported external forge returned $rc instead of refusal"
  [ ! -s "$out" ] || fail "unsupported external forge emitted a delivery contract"
  [ "$(cat "$err")" = "error: test: unknown forge 'external' (expected none, gerrit, or forgejo)" ] \
    || fail "unsupported external forge did not explain its supported alternatives: $(cat "$err")"
  pass "external-forge direct-PR is refused with the exact supported-forge diagnostic"
}

test_external_forge_brief_is_not_published() {
  local home="$TMP_ROOT/external-brief-home" rc=0
  local out="$TMP_ROOT/external-brief.out" err="$TMP_ROOT/external-brief.err"
  mkdir -p "$home"
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" external-pr fixture --mode direct-PR --forge external \
    >"$out" 2>"$err" || rc=$?
  [ "$rc" -eq 1 ] || fail "external-forge brief returned $rc instead of refusal"
  [ ! -s "$out" ] || fail "refused external-forge brief announced success"
  [ "$(cat "$err")" = "error: fm-brief.sh --forge: unknown forge 'external' (expected none, gerrit, or forgejo)" ] \
    || fail "external-forge brief did not report its exact refusal: $(cat "$err")"
  [ ! -e "$home/data/external-pr/brief.md" ] || fail "refused external forge published worker instructions"
  pass "external-forge direct-PR instructions are refused without publishing a brief"
}

test_external_forge_direct_pr_is_refused
test_external_forge_brief_is_not_published
test_worker_role_names_skill_and_fallback_file


echo "all fm-dod-lib tests passed"
