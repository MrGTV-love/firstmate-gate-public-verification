#!/usr/bin/env bash
# Record-less teardown --copy tests (fm-teardown-by-path-edge).
set -u

# shellcheck source=tests/fm-teardown-by-path-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-by-path-helpers.sh"

# A registration held by a link whose target cannot be checked is an unreadable registration, so the
# copy it hides is kept and the refusal names the registration, for a present copy and for a gone copy
# that has an audit line (never reported "already gone"). Each fixture bites: git itself exits 0 and
# leaves the registration out. The dangling cases run as any user; the untraversable ones need a
# permission bit root ignores and are skipped as root, saying so.
test_by_path_refuses_a_copy_whose_registration_is_held_by_a_link_that_cannot_be_checked() {
  local shape scenario label case_dir rc store entry hidden list skipped=
  for shape in gitdir-link-dangling gitdir-link-untraversable entry-link-dangling entry-link-untraversable; do
    case "$shape" in
      *-untraversable) [ "$(id -u)" != 0 ] || { skipped="$skipped $shape"; continue; } ;;
    esac
    for scenario in present gone; do
      label="by-path-link-$shape-$scenario"
      make_by_path_case "$label"
      case_dir=$BP_CASE
      BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
      store=$BP_CLONE/.git/worktrees
      if [ "$scenario" = gone ]; then
        rc=0
        run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        expect_code 0 "$rc" "$label: the removal that leaves the audit line must succeed: $(cat "$case_dir/stderr")"
        assert_absent "$BP_COPY" "$label: the copy was not removed"
        # The same path registered again and then removed behind git's back: a stale registration.
        git -C "$case_dir/project" worktree add -q -b "fm/stale-$label" "$BP_COPY" main
        rm -rf "${BP_COPY:?}"
      fi
      entry=$(by_path_registration_entry "$BP_CLONE" "$BP_COPY") || fail "$label: the registration is not in the fixture"
      by_path_hide_registration "$case_dir" "$store" "$entry" "$shape" existing
      hidden=$(by_path_hidden_part "$store" "$entry" "$shape")
      [ -L "$hidden" ] || { chmod 755 "$case_dir/sealed" 2>/dev/null; fail "$label: the fixture did not make the registration a link"; }
      if [ -e "$hidden" ]; then chmod 755 "$case_dir/sealed" 2>/dev/null; fail "$label: the fixture's link target can still be checked"; fi
      rc=0
      list=$(git -C "$BP_CLONE" worktree list --porcelain 2>/dev/null) || rc=$?
      if [ "$rc" != 0 ] || printf '%s\n' "$list" | grep -Fqx "worktree $BP_COPY"; then
        chmod 755 "$case_dir/sealed" 2>/dev/null
        fail "$label: the fixture does not bite: git exited $rc and still lists the registration"
      fi
      rc=0
      run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      chmod 755 "$case_dir/sealed" 2>/dev/null || true
      expect_code 1 "$rc" "$label: a registration held by an unreadable link must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'could not be read' "$case_dir/stderr" "$label: the refusal does not say the registration could not be read"
      assert_grep "$hidden" "$case_dir/stderr" "$label: the refusal does not name the registration $hidden"
      if grep -Fq 'already gone' "$case_dir/stderr"; then fail "$label: a copy was reported done"; fi
      [ -L "$hidden" ] || fail "$label: the refused run changed the registration"
      assert_absent "$case_dir/treehouse.log" "$label: the provider was called"
      if [ "$scenario" = present ]; then
        assert_present "$BP_COPY" "$label: the copy was removed"
        assert_absent "$case_dir/data/record-less-copy-removals.log" "$label: an audit record was written for a refused run"
        assert_absent "$case_dir/git-remove.log" "$label: git worktree remove was called"
      else
        assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "$label: the refused run changed the audit record"
        assert_equals 1 "$(wc -l < "$case_dir/git-remove.log" | tr -d ' ')" "$label: the refused run called git worktree remove"
      fi
    done
  done
  if [ -n "$skipped" ]; then pass "skipped as root, a permission bit does not stop root:$skipped"; fi
  pass 'teardown --copy keeps a copy, and does not report a gone copy done, while a registration is held by a link that cannot be checked, and names that registration'
}
# Another registration the clone keeps, held by a link that cannot be checked, is not hidden by the
# readable registration beside it (the copy's own), whichever sorts first; once it is gone the same
# copy goes. A registration folder with neither a gitdir file nor a gitdir link is a broken
# registration git ignores, and the copy still goes with it beside.
test_by_path_refuses_while_another_registration_is_held_by_a_link_that_cannot_be_checked() {
  local spec shape name label case_dir rc store hidden list
  for spec in gitdir-link-dangling:a-ghost gitdir-link-dangling:z-ghost gitdir-link-untraversable:a-ghost entry-link-dangling:z-ghost entry-link-untraversable:z-ghost; do
    shape=${spec%%:*}
    name=${spec##*:}
    case "$shape" in
      *-untraversable) [ "$(id -u)" != 0 ] || continue ;;
    esac
    label="by-path-link-sibling-$shape-$name"
    make_by_path_case "$label"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    store=$BP_CLONE/.git/worktrees
    by_path_hide_registration "$case_dir" "$store" "$name" "$shape" planted
    hidden=$(by_path_hidden_part "$store" "$name" "$shape")
    if [ -e "$hidden" ]; then chmod 755 "$case_dir/sealed" 2>/dev/null; fail "$label: the fixture's link target can still be checked"; fi
    rc=0
    list=$(git -C "$BP_CLONE" worktree list --porcelain 2>/dev/null) || rc=$?
    if [ "$rc" != 0 ] || ! printf '%s\n' "$list" | grep -Fqx "worktree $BP_COPY"; then
      chmod 755 "$case_dir/sealed" 2>/dev/null
      fail "$label: the fixture does not bite: git exited $rc and does not list the readable registration"
    fi
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    chmod 755 "$case_dir/sealed" 2>/dev/null || true
    expect_code 1 "$rc" "$label: a registration held by an unreadable link must refuse beside a readable one: $(cat "$case_dir/stderr")"
    assert_grep 'could not be read' "$case_dir/stderr" "$label: the refusal does not say the registration could not be read"
    assert_grep "$hidden" "$case_dir/stderr" "$label: the refusal does not name the registration $hidden"
    by_path_assert_untouched "$case_dir" "$label"
    rm -rf "${store:?}/${name:?}"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$label: with the link gone the same copy goes: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "$label: the copy was not removed"
  done
  make_by_path_case by-path-link-sibling-no-gitdir
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  mkdir -p "$BP_CLONE/.git/worktrees/broken-no-gitdir"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-link-sibling-no-gitdir: a registration folder with no gitdir is a broken one git ignores and must not refuse: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-link-sibling-no-gitdir: the copy was not removed'
  pass 'teardown --copy refuses beside a readable registration while another is held by a link that cannot be checked, and still proceeds beside a registration folder with no gitdir'
}
# A registration whose name begins with a dot (`.ghost`, `..ghost`) is a registration like any other: the
# scan reads every name under the store but `.` and `..`, so one held by a link to nothing, beside the
# readable registration of the copy (or of a gone copy's stale registration), refuses, for a present copy and
# for an audited gone copy, and the refusal names the registration that failed.
test_by_path_refuses_while_a_dot_named_registration_is_held_by_a_link_to_nothing() {
  local spec shape name scenario label case_dir rc store hidden list
  for spec in gitdir-link-dangling:..ghost gitdir-link-dangling:.ghost entry-link-dangling:..ghost; do
    shape=${spec%%:*}
    name=${spec##*:}
    for scenario in present gone; do
      label="by-path-dot-$shape-$name-$scenario"
      make_by_path_case "$label"
      case_dir=$BP_CASE
      BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
      store=$BP_CLONE/.git/worktrees
      if [ "$scenario" = gone ]; then
        rc=0
        run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        expect_code 0 "$rc" "$label: the removal that leaves the audit line must succeed: $(cat "$case_dir/stderr")"
        assert_absent "$BP_COPY" "$label: the copy was not removed"
        git -C "$case_dir/project" worktree add -q -b "fm/stale-dot-$shape-${name//./}" "$BP_COPY" main
        rm -rf "${BP_COPY:?}"
      fi
      by_path_hide_registration "$case_dir" "$store" "$name" "$shape" planted
      hidden=$(by_path_hidden_part "$store" "$name" "$shape")
      [ -L "$hidden" ] && [ ! -e "$hidden" ] || fail "$label: the fixture's link is not a link to nothing"
      rc=0
      list=$(git -C "$BP_CLONE" worktree list --porcelain 2>/dev/null) || rc=$?
      if [ "$rc" != 0 ] || ! printf '%s\n' "$list" | grep -Fqx "worktree $BP_COPY"; then
        fail "$label: the fixture does not bite: git exited $rc and does not list the readable registration"
      fi
      rc=0
      run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 1 "$rc" "$label: a dot-named registration held by a link to nothing must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'could not be read' "$case_dir/stderr" "$label: the refusal does not say the registration could not be read"
      assert_grep "$hidden" "$case_dir/stderr" "$label: the refusal does not name the registration $hidden"
      if grep -Fq 'already gone' "$case_dir/stderr"; then fail "$label: a copy was reported done"; fi
      if [ "$scenario" = present ]; then
        by_path_assert_untouched "$case_dir" "$label"
      else
        assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "$label: the refused run changed the audit record"
        assert_equals 1 "$(wc -l < "$case_dir/git-remove.log" | tr -d ' ')" "$label: the refused run called git worktree remove"
      fi
    done
  done
  pass 'teardown --copy reads registrations whose names begin with a dot, refusing for a present copy and a gone copy and naming the one that failed'
}
# A registration path reaches the refusal byte-exact: a registration whose name holds a newline, held by a
# link to nothing beside the readable one, is named in full, %q-quoted on one line.
test_by_path_names_a_registration_whose_name_holds_a_newline() {
  local case_dir rc store name hidden want
  make_by_path_case by-path-newline-registration
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  store=$BP_CLONE/.git/worktrees
  name=..ghost$'\n'suffix
  by_path_hide_registration "$case_dir" "$store" "$name" gitdir-link-dangling planted
  hidden=$(by_path_hidden_part "$store" "$name" gitdir-link-dangling)
  [ -L "$store/$name/gitdir" ] && [ ! -e "$store/$name/gitdir" ] || fail 'by-path-newline-registration: the fixture is not a link to nothing'
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-newline-registration: must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'could not be read' "$case_dir/stderr" 'by-path-newline-registration: the refusal does not say the registration could not be read'
  printf -v want '(registration %q cannot be read)' "$store/$name/gitdir"
  assert_grep "$want" "$case_dir/stderr" "by-path-newline-registration: the refusal does not name the full registration path $want"
  by_path_assert_untouched "$case_dir" by-path-newline-registration
  [ -n "$hidden" ] || fail 'by-path-newline-registration: no hidden part'
  pass 'teardown --copy names a registration whose name holds a newline in full'
}
# A git whose `worktree list` prints one nested path and then fails, with every registration readable, is a
# list that could not be read: the refusal says so and names no registration, because the registration scan
# found none unreadable. The listed path is not taken for one.
test_by_path_names_no_registration_when_the_listing_fails_after_partial_output() {
  local case_dir rc
  make_by_path_case by-path-partial-list
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" worktree list "*) printf 'worktree %s\0' "$BP_COPY"; exit 128 ;;
  *" worktree remove "*) printf '%s\n' "\$*" >> "$case_dir/git-remove.log" ;;
esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-partial-list: a listing that fails must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'could not be read' "$case_dir/stderr" 'by-path-partial-list: the refusal does not say the list could not be read'
  assert_no_grep '(registration ' "$case_dir/stderr" 'by-path-partial-list: the refusal named a registration the scan found readable'
  by_path_assert_untouched "$case_dir" by-path-partial-list
  pass 'teardown --copy names no registration when the git listing fails after partial output'
}
# Git repositories the copy's own clone does not register, such as a separate clone or a worktree of
# another project under .claude/ (which the clean proof skips), would go with the copy and their
# commits with them. Every one found is refused; the same copy goes once it holds none.
test_by_path_refuses_an_unregistered_nested_repository_under_the_copy() {
  local shape case_dir rc nested other
  for shape in clone other-worktree; do
    make_by_path_case "by-path-nested-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    nested=$BP_COPY/.claude/nested-$shape
    mkdir -p "${nested%/*}"
    # .claude/ is ignored in the clone, as it is in a real project, so git worktree remove
    # does not see the nested repository either.
    printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
    case "$shape" in
      clone)
        git clone -q "$case_dir/project" "$nested" || fail "by-path-nested-$shape: cannot clone the fixture"
        ;;
      other-worktree)
        other=$case_dir/other-project
        git init -q -b main "$other" || fail "by-path-nested-$shape: cannot create the other project"
        git -C "$other" commit -q --allow-empty -m 'other project' || fail "by-path-nested-$shape: cannot commit in the other project"
        git -C "$other" worktree add -q -b fm/other "$nested" main || fail "by-path-nested-$shape: cannot add the other worktree"
        ;;
    esac
    printf 'unpushed work\n' > "$nested/unpushed.txt"
    git -C "$nested" add unpushed.txt
    git -C "$nested" commit -qm 'unpushed work in a repository nothing registers'
    BP_NESTED_HEAD=$(git -C "$nested" rev-parse HEAD)
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-nested-$shape: a copy holding an unregistered repository must refuse: $(cat "$case_dir/stderr")"
    assert_grep "nested-$shape" "$case_dir/stderr" "by-path-nested-$shape: the refusal does not name the repository"
    assert_present "$nested/unpushed.txt" "by-path-nested-$shape: the nested repository's work is gone"
    assert_equals "$BP_NESTED_HEAD" "$(git -C "$nested" rev-parse HEAD)" "by-path-nested-$shape: the nested repository's HEAD moved"
    by_path_assert_untouched "$case_dir" "by-path-nested-$shape"
    rm -rf "$nested"
    [ "$shape" != other-worktree ] || git -C "$other" worktree prune
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-nested-$shape: the same copy without the nested repository must go: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-nested-$shape: the copy was not removed"
  done
  pass 'teardown --copy refuses a copy holding an unregistered Git repository or another project worktree, and removes the same copy once it holds none'
}
# The audit record is written before anything is removed, so a record that cannot be written leaves
# the copy where it is. A directory or a dangling link at the record path refuses for any user.
test_by_path_refuses_when_the_audit_record_cannot_be_written() {
  local shape case_dir rc record
  for shape in directory dangling-link; do
    make_by_path_case "by-path-audit-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    record=$case_dir/data/record-less-copy-removals.log
    mkdir -p "$case_dir/data"
    case "$shape" in
      directory) mkdir "$record" ;;
      dangling-link) ln -s "$case_dir/no-such-target" "$record" ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-audit-$shape: a record that cannot be written must refuse: $(cat "$case_dir/stderr")"
    assert_grep 'cannot be written, and nothing is removed without it' "$case_dir/stderr" "by-path-audit-$shape: no named reason"
    assert_present "$BP_COPY" "by-path-audit-$shape: the copy was removed without its audit record"
    by_path_registered "$BP_CLONE" "$BP_COPY" || fail "by-path-audit-$shape: the copy is no longer registered"
    assert_equals "$BP_HEAD" "$(git -C "$BP_COPY" rev-parse HEAD)" "by-path-audit-$shape: the copy's HEAD moved"
    assert_absent "$case_dir/git-remove.log" "by-path-audit-$shape: git worktree remove was called"
    rm -rf "$record"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-audit-$shape: with a writable record path the copy goes: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-audit-$shape: the copy was not removed"
    assert_equals 1 "$(wc -l < "$record" | tr -d ' ')" "by-path-audit-$shape: not exactly one audit record"
  done
  pass 'teardown --copy removes nothing when its audit record cannot be written, and removes the copy with one audit line once it can'
}
# The by-path exception to the held-task rule lets a bundle-held copy go on a captain-held row alone.
# Its harm rows are judged where the exception is granted: H1 a live task record in any local home names
# the copy, H2 a live task's claim on the copy's slot (a claim naming the run's own record id too),
# H3 other work no bundle holds inside the copy (a registered worktree, or a Git repository or worktree
# no clone registers, a bare repository included, under ignored .claude too), H4 a commit the bundle
# record does not hold, H5 a process in the copy or holding a file open in it, H6 a Vernant creation
# lock whose launcher is live, H7 a dirty tree or an ignored file that exists nowhere else. Each harm is
# made at the first `git bundle verify`, after every earlier check has passed, so the exception is the
# check that refuses it: its refusal names the row, and the final REFUSED line names it too. The control
# run, and a dead launcher, with every row clear, remove the same bundle-held copy.
test_by_path_exception_to_the_held_task_rule_judges_each_harm_row() {
  local shape case_dir rc mate nested other pid rule reason last record tip
  for shape in control h1-record-this-home h1-record-other-home h2-claim-record-id h3-nested-clone h3-other-worktree h3-registered-worktree h3-bare-repository h4-missing-tip h5-process-cwd h5-open-file h6-live-launcher h6-dead-launcher h7-dirty-tree h7-unique-ignored; do
    case "$shape" in h2-*) by_path_bundle_held_case "by-path-exc-$shape" slot ;; *) by_path_bundle_held_case "by-path-exc-$shape" ;; esac
    case_dir=$BP_CASE
    mate=$case_dir/mate-home
    nested=$BP_COPY/.claude/nested
    pid=
    record=$case_dir/data/rec-1/preservation-bundles.tsv
    mkdir -p "$mate/state" "$mate/data" "$BP_HOME/data" "$case_dir/staged"
    printf -- '- mate-x - fixture scope (home: %s; scope: fixture; projects: project; added 2026-11-25)\n' "$mate" > "$BP_HOME/data/secondmates.md"
    by_path_plant_at_first_verify "$case_dir"
    : > "$case_dir/plant.sh"
    case "$shape" in
      h1-record-this-home)
        rule=active-record-owner reason="task task-x1's active record names it"
        fm_write_meta "$case_dir/staged/task-x1.meta" "window=firstmate:fm-task-x1" "kind=ship" "home=$BP_COPY" "spawn_gen=by-path-test"
        printf 'mv %q %q\n' "$case_dir/staged/task-x1.meta" "$case_dir/state/task-x1.meta" > "$case_dir/plant.sh" ;;
      h1-record-other-home)
        rule=active-record-owner reason="task task-x1's active record names it"
        fm_write_meta "$case_dir/staged/task-x1.meta" "window=firstmate:fm-task-x1" "kind=ship" "prior_worktree=$BP_COPY" "spawn_gen=by-path-test"
        printf 'mv %q %q\n' "$case_dir/staged/task-x1.meta" "$mate/state/task-x1.meta" > "$case_dir/plant.sh" ;;
      h2-claim-record-id)
        rule=active-record-owner reason='is claimed by task rec-1, whose record is live'
        printf 'task=rec-1\nhome=%s\n' "$mate" > "$case_dir/staged/claim"
        fm_write_meta "$case_dir/staged/rec-1.meta" "window=firstmate:fm-rec-1" "kind=ship" "spawn_gen=by-path-test"
        printf 'mv %q %q\nmv %q %q\n' "$case_dir/staged/claim" "$case_dir/pool/1/.fm-slot-owner" \
          "$case_dir/staged/rec-1.meta" "$mate/state/rec-1.meta" > "$case_dir/plant.sh" ;;
      h3-nested-clone)
        rule=registered-copy-proven reason='that no clone registers'
        printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        mkdir -p "${nested%/*}"
        git clone -q "$case_dir/project" "$case_dir/staged/nested" || fail "by-path-exc-$shape: cannot clone the fixture"
        printf 'unpushed work\n' > "$case_dir/staged/nested/unpushed.txt"
        git -C "$case_dir/staged/nested" add unpushed.txt
        git -C "$case_dir/staged/nested" commit -qm 'unpushed work in a repository nothing registers'
        BP_NESTED_HEAD=$(git -C "$case_dir/staged/nested" rev-parse HEAD)
        printf 'mv %q %q\n' "$case_dir/staged/nested" "$nested" > "$case_dir/plant.sh" ;;
      h3-other-worktree)
        rule=registered-copy-proven reason='that no clone registers'
        printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        mkdir -p "${nested%/*}"
        other=$case_dir/other-project
        git init -q -b main "$other" || fail "by-path-exc-$shape: cannot create the other project"
        git -C "$other" commit -q --allow-empty -m 'other project' || fail "by-path-exc-$shape: cannot commit in the other project"
        printf 'git -C %q worktree add -q -b fm/other %q main\nprintf %q > %q\ngit -C %q add unpushed.txt\ngit -C %q commit -qm %q\n' \
          "$other" "$nested" 'unpushed work\n' "$nested/unpushed.txt" "$nested" "$nested" 'unpushed work in a repository nothing registers' > "$case_dir/plant.sh" ;;
      h3-registered-worktree)
        rule=registered-copy-proven reason='holds registered worktree'
        printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        mkdir -p "$BP_COPY/.claude"
        printf 'git -C %q worktree add -q -b fm/inner %q HEAD\n' "$BP_COPY" "$BP_COPY/.claude/inner" > "$case_dir/plant.sh" ;;
      h3-bare-repository)
        rule=registered-copy-proven reason='that no clone registers'
        printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        nested=$BP_COPY/.claude/backup.git
        mkdir -p "${nested%/*}"
        git clone -q --bare "$case_dir/project" "$case_dir/staged/backup.git" || fail "by-path-exc-$shape: cannot create the bare repository"
        BP_NESTED_HEAD=$(git --git-dir="$case_dir/staged/backup.git" commit-tree 'HEAD^{tree}' -p HEAD -m 'unlanded commit only a bare repository holds')
        git --git-dir="$case_dir/staged/backup.git" update-ref refs/heads/unlanded "$BP_NESTED_HEAD"
        printf 'mv %q %q\n' "$case_dir/staged/backup.git" "$nested" > "$case_dir/plant.sh" ;;
      h4-missing-tip)
        rule=copy-preserved reason="record does not list unlanded tip $BP_HEAD"
        tip=$(git -C "$case_dir/project" rev-parse main)
        awk -F'\t' -v OFS='\t' -v tip="$tip" '{ $3 = tip; print }' "$record" > "$case_dir/staged/record"
        printf 'mv %q %q\n' "$case_dir/staged/record" "$record" > "$case_dir/plant.sh" ;;
      h5-process-cwd)
        rule=process-cwd-owner reason='is running in it'
        # shellcheck disable=SC2016 # $1 is expanded by the planted bash, not here.
        by_path_plant_process "$case_dir" "$(printf '(cd %q && exec bash -c %q bash %q)' "$BP_COPY" 'echo $$ > "$1"; exec sleep 300' "$case_dir/planted.pid")" > "$case_dir/plant.sh" ;;
      h5-open-file)
        rule=process-cwd-owner reason='is in use: process'
        # shellcheck disable=SC2016 # $1 and $2 are expanded by the planted bash, not here.
        by_path_plant_process "$case_dir" "$(printf 'bash -c %q bash %q %q' 'exec 3< "$1"; echo $$ > "$2"; exec sleep 300' "$BP_COPY/.git" "$case_dir/planted.pid")" > "$case_dir/plant.sh" ;;
      h6-live-launcher | h6-dead-launcher)
        rule=lock-launcher-owner reason='launcher'
        by_path_vernant_driver "$case_dir"
        if [ "$shape" = h6-live-launcher ]; then
          teardown_fixture_start "$case_dir" KILL sleep 300
          pid=$TEARDOWN_FIXTURE_PID
        else
          dead_launcher_pid
          pid=$FOREIGN_DEAD_PID
        fi
        printf 'git -C %q worktree lock --reason %q %q\n' "$case_dir/project" \
          "vernant-session-active owner=launcher:$pid launcher=$pid" "$BP_COPY" > "$case_dir/plant.sh" ;;
      h7-dirty-tree)
        rule=copy-preserved reason='uncommitted'
        printf 'printf %q >> %q\n' 'an edit no commit holds\n' "$BP_COPY/work.txt" > "$case_dir/plant.sh" ;;
      h7-unique-ignored)
        rule=copy-ignored-files reason='ignored files that exist nowhere else: secret.txt'
        printf '%s\n' secret.txt >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        printf 'printf %q > %q\n' 'exists nowhere else\n' "$BP_COPY/secret.txt" > "$case_dir/plant.sh" ;;
    esac
    rc=0
    FM_TEARDOWN_VERNANT_PYTHON="$case_dir/vernant-python" run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ -s "$case_dir/planted.pid" ]; then
      pid=$(cat "$case_dir/planted.pid")
      teardown_fixture_track "$pid"
    fi
    assert_present "$case_dir/planted" "by-path-exc-$shape: the route never reached its own bundle verification: $(cat "$case_dir/stderr")"
    if [ "$shape" = control ] || [ "$shape" = h6-dead-launcher ]; then
      expect_code 0 "$rc" "by-path-exc-$shape: with every harm row clear the bundle-held copy goes: $(cat "$case_dir/stderr")"
      assert_absent "$BP_COPY" "by-path-exc-$shape: the copy was not removed"
      [ "$shape" != h6-dead-launcher ] || assert_equals 1 "$(wc -l < "$case_dir/closeout.log" | tr -d ' ')" "by-path-exc-$shape: the closeout driver did not run exactly once"
      assert_grep "land-or-drop call for bundle $case_dir/bundles/work.bundle is held on task bundle-call" "$case_dir/stderr" "by-path-exc-$shape: the call was not named"
      assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "by-path-exc-$shape: not exactly one audit record"
    else
      expect_code 1 "$rc" "by-path-exc-$shape: a harm row that holds must refuse the bundle-held copy: $(cat "$case_dir/stderr")"
      assert_grep 'the by-path exception to the held-task rule does not apply' "$case_dir/stderr" "by-path-exc-$shape: the exception did not refuse: $(cat "$case_dir/stderr")"
      assert_grep " rule=$rule " "$case_dir/stderr" "by-path-exc-$shape: the typed refusal does not name rule $rule: $(cat "$case_dir/stderr")"
      last=$(grep '^REFUSED:' "$case_dir/stderr" | tail -n 1)
      case "$last" in
        *"(rule=$rule): "*"$reason"*) ;;
        *) fail "by-path-exc-$shape: the final REFUSED line does not name rule $rule and its reason ($reason): $last" ;;
      esac
      by_path_assert_untouched "$case_dir" "by-path-exc-$shape"
      assert_absent "$case_dir/data/rec-1/preserved-bundles" "by-path-exc-$shape: the bundle was stored for a refused run"
      case "$shape" in
        h3-nested-clone | h3-other-worktree)
          assert_present "$nested/unpushed.txt" "by-path-exc-$shape: the nested repository's work is gone"
          git -C "$nested" cat-file -e "$(git -C "$nested" rev-parse HEAD)" || fail "by-path-exc-$shape: the nested repository lost its commit" ;;
        h3-bare-repository)
          git --git-dir="$nested" cat-file -e "$BP_NESTED_HEAD" || fail "by-path-exc-$shape: the bare repository lost its commit" ;;
        h3-registered-worktree)
          assert_present "$BP_COPY/.claude/inner" "by-path-exc-$shape: the inner worktree is gone" ;;
        h5-process-cwd | h5-open-file | h6-live-launcher)
          kill -0 "$pid" 2>/dev/null || fail "by-path-exc-$shape: the run signalled the process"
          case "$shape" in
            h5-open-file) assert_grep "human-only-exit: Which task or person owns process $pid, which holds $BP_COPY/.git open in $BP_COPY?" "$case_dir/stderr" "by-path-exc-$shape: the owner question does not name the holder and the file it holds open: $(cat "$case_dir/stderr")" ;;
            h5-process-cwd) assert_grep "human-only-exit: Which task or person owns process $pid, which is running in $BP_COPY?" "$case_dir/stderr" "by-path-exc-$shape: the owner question does not name the process running in the copy: $(cat "$case_dir/stderr")" ;;
            h6-live-launcher) assert_grep "human-only-exit: Is launcher $pid, named in the creation lock on $BP_COPY" "$case_dir/stderr" "by-path-exc-$shape: the owner question does not name the launcher: $(cat "$case_dir/stderr")" ;;
          esac
          assert_no_grep 'process unknown' "$case_dir/stderr" "by-path-exc-$shape: the owner question names no process"
          assert_no_grep 'launcher unknown' "$case_dir/stderr" "by-path-exc-$shape: the owner question names no launcher"
          [ "$shape" != h6-live-launcher ] || assert_absent "$case_dir/closeout.log" "by-path-exc-$shape: the driver executed a release" ;;
      esac
    fi
    [ -z "$pid" ] || teardown_fixture_stop "$pid"
  done
  pass 'the by-path exception to the held-task rule itself refuses each harm row made after every earlier check, names that row in the final REFUSED line, and removes the bundle-held copy while every row is clear'
}
# A by-path exception row that only could not read its input is no policy judgment: a failed process
# scan, an unreadable slot claim, a repository scan that cannot finish and a malformed bundle record,
# each made at the first `git bundle verify`, refuse with rule inspection-unavailable, and no policy
# refusal or friction event is recorded for them.
test_by_path_exception_gives_an_unreadable_input_no_policy_row() {
  local shape case_dir rc last reason
  for shape in lsof-failed claim-unreadable scan-unfinished record-malformed; do
    case "$shape" in claim-*) by_path_bundle_held_case "by-path-exc-unread-$shape" slot ;; *) by_path_bundle_held_case "by-path-exc-unread-$shape" ;; esac
    case_dir=$BP_CASE
    by_path_plant_at_first_verify "$case_dir"
    : > "$case_dir/plant.sh"
    case "$shape" in
      lsof-failed)
        reason='the process scan failed'
        # shellcheck disable=SC2016 # The fake lsof, not this shell, expands its own arguments.
        printf '#!/usr/bin/env bash\n[ "${1:-}" != -nP ] || [ ! -e %q ] || exit 1\nexec %q "$@"\n' "$case_dir/planted" "$REAL_LSOF_FOR_TEST" > "$case_dir/fakebin/lsof"
        chmod +x "$case_dir/fakebin/lsof" ;;
      claim-unreadable)
        reason='cannot be read, so who the slot belongs to is unknown'
        printf 'mkdir %q\n' "$case_dir/pool/1/.fm-slot-owner" > "$case_dir/plant.sh" ;;
      scan-unfinished)
        reason='could not be scanned for other Git repositories'
        printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
        printf 'mkdir -p %q\nchmod 000 %q\n' "$BP_COPY/.claude/sealed" "$BP_COPY/.claude/sealed" > "$case_dir/plant.sh" ;;
      record-malformed)
        reason='malformed preservation record'
        printf 'printf %q > %q\n' 'not a bundle record\n' "$case_dir/data/rec-1/preservation-bundles.tsv" > "$case_dir/plant.sh" ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ ! -d "$BP_COPY/.claude/sealed" ] || chmod 755 "$BP_COPY/.claude/sealed"
    assert_present "$case_dir/planted" "by-path-exc-unread-$shape: the route never reached its own bundle verification: $(cat "$case_dir/stderr")"
    expect_code 1 "$rc" "by-path-exc-unread-$shape: an unreadable input must still refuse: $(cat "$case_dir/stderr")"
    assert_grep 'the by-path exception to the held-task rule does not apply' "$case_dir/stderr" "by-path-exc-unread-$shape: the exception did not refuse: $(cat "$case_dir/stderr")"
    last=$(grep '^REFUSED:' "$case_dir/stderr" | tail -n 1)
    case "$last" in
      *"(rule=inspection-unavailable): "*"$reason"*) ;;
      *) fail "by-path-exc-unread-$shape: the final REFUSED line does not name rule inspection-unavailable and its reason ($reason): $last" ;;
    esac
    if grep -q '^REFUSED: guard=' "$case_dir/stderr"; then fail "by-path-exc-unread-$shape: an unreadable input was refused as a policy row: $(cat "$case_dir/stderr")"; fi
    assert_absent "$BP_HOME/state/friction.jsonl" "by-path-exc-unread-$shape: a friction event was recorded for an unreadable input"
    by_path_assert_untouched "$case_dir" "by-path-exc-unread-$shape"
  done
  pass 'an exception row that only could not read its input refuses with rule inspection-unavailable and records no policy refusal'
}
# The exception's own reason is the last word: harm that appears after every earlier check has passed (a
# nested repository planted at the first `git bundle verify`) is refused by the by-path exception, and the
# final REFUSED line names that row, not the generic "HEAD is not proved landed" envelope.
test_by_path_exception_refusal_keeps_its_own_reason() {
  local case_dir rc nested
  by_path_bundle_held_case by-path-exc-reason
  case_dir=$BP_CASE
  printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
  nested=$BP_COPY/.claude/planted
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" bundle verify "*)
    if [ ! -e "$case_dir/planted" ]; then
      : > "$case_dir/planted"
      mkdir -p "$BP_COPY/.claude"
      "$REAL_GIT_FOR_TEST" clone -q "$case_dir/project" "$nested"
    fi ;;
  *" worktree remove "*) printf '%s\n' "\$*" >> "$case_dir/git-remove.log" ;;
esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-exc-reason: harm planted after the early checks must refuse: $(cat "$case_dir/stderr")"
  assert_present "$nested/.git" 'by-path-exc-reason: the planted repository was not planted'
  assert_grep 'bundle preservation unavailable' "$case_dir/stderr" 'by-path-exc-reason: the exception did not refuse'
  grep '^REFUSED:' "$case_dir/stderr" | tail -n 1 | grep -Fq 'no clone registers' || fail "by-path-exc-reason: the final REFUSED line does not carry the exception's reason: $(cat "$case_dir/stderr")"
  if grep '^REFUSED:' "$case_dir/stderr" | grep -Fq 'is not proved landed'; then fail 'by-path-exc-reason: a REFUSED line is the generic landing envelope'; fi
  by_path_assert_untouched "$case_dir" by-path-exc-reason
  pass 'a refusal by the by-path exception keeps the exception own reason as the final REFUSED text'
}
# A bare repository carries no .git entry; the scan finds it by its HEAD, objects and refs together, under
# ignored .claude too, and a commit only it holds is never deleted with the copy.
test_by_path_refuses_a_bare_repository_holding_an_unpushed_commit_under_claude() {
  local case_dir rc nested commit
  make_by_path_case by-path-bare
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
  nested=$BP_COPY/.claude/backup.git
  mkdir -p "${nested%/*}"
  git clone -q --bare "$case_dir/project" "$nested" || fail 'by-path-bare: cannot create the bare repository'
  commit=$(git --git-dir="$nested" commit-tree 'HEAD^{tree}' -p HEAD -m 'unlanded commit only a bare repository holds')
  git --git-dir="$nested" update-ref refs/heads/unlanded "$commit"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-bare: a copy holding a bare repository must refuse: $(cat "$case_dir/stderr")"
  assert_grep "$nested" "$case_dir/stderr" 'by-path-bare: the refusal does not name the bare repository'
  git --git-dir="$nested" cat-file -e "$commit" || fail 'by-path-bare: the bare repository lost its commit'
  by_path_assert_untouched "$case_dir" by-path-bare
  rm -rf "$nested"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-bare: the same copy without the bare repository must go: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-bare: the copy was not removed'
  pass 'teardown --copy refuses a copy holding a bare repository with an unpushed commit under .claude, and removes the same copy once it holds none'
}
# .claude and .opencode are preserved whole (the retained mode) before the removal: a unique ignored file
# there is found in data/<record-id>/nested-copy-preserved afterwards instead of being lost or refused.
# One that git does not ignore is untracked content and stops git's own non-forced removal, and a preserve
# that cannot publish leaves the copy where it is.
test_by_path_preserves_claude_whole_and_removes_the_copy() {
  local shape case_dir rc kept command root want
  for shape in ignored not-ignored preserve-cannot-publish; do
    make_by_path_case "by-path-claude-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    mkdir -p "$BP_COPY/.claude/sub" "$BP_COPY/.opencode"
    printf 'unique settings\n' > "$BP_COPY/.claude/settings.local.json"
    printf 'unique note\n' > "$BP_COPY/.claude/sub/note.txt"
    printf 'unique opencode state\n' > "$BP_COPY/.opencode/state.json"
    [ "$shape" = not-ignored ] || printf '%s\n' .claude/ .opencode/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
    if [ "$shape" = preserve-cannot-publish ]; then
      mkdir -p "$case_dir/data/pres-1"
      printf 'a file where the preserve parent must be a directory\n' > "$case_dir/data/pres-1/nested-copy-preserved"
    fi
    rc=0
    run_by_path "$case_dir" "$BP_COPY" --record-id pres-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    case "$shape" in
      ignored)
        expect_code 0 "$rc" "by-path-claude-$shape: a copy whose only unique files sit under .claude and .opencode must go: $(cat "$case_dir/stderr")"
        assert_absent "$BP_COPY" "by-path-claude-$shape: the copy was not removed"
        kept=$(find "$case_dir/data/pres-1/nested-copy-preserved" -type d -name files -print -quit 2>/dev/null)
        [ -n "$kept" ] || fail "by-path-claude-$shape: nothing was preserved under data/pres-1/nested-copy-preserved"
        assert_equals 'unique settings' "$(cat "$kept/.claude/settings.local.json")" "by-path-claude-$shape: .claude/settings.local.json was not preserved with its bytes"
        assert_equals 'unique note' "$(cat "$kept/.claude/sub/note.txt")" "by-path-claude-$shape: .claude/sub/note.txt was not preserved with its bytes"
        assert_equals 'unique opencode state' "$(cat "$kept/.opencode/state.json")" "by-path-claude-$shape: .opencode/state.json was not preserved with its bytes" ;;
      not-ignored)
        expect_code 1 "$rc" "by-path-claude-$shape: untracked, not ignored .claude content stops git's own removal: $(cat "$case_dir/stderr")"
        by_path_assert_untouched "$case_dir" "by-path-claude-$shape"
        assert_present "$BP_COPY/.claude/settings.local.json" "by-path-claude-$shape: the settings file is gone" ;;
      preserve-cannot-publish)
        expect_code 1 "$rc" "by-path-claude-$shape: a preserve that cannot publish must keep the copy: $(cat "$case_dir/stderr")"
        assert_grep 'could not be preserved' "$case_dir/stderr" "by-path-claude-$shape: no named reason"
        grep '^completing-command: ' "$case_dir/stderr" | grep -Fq -- "fm-teardown.sh --copy $BP_COPY --record-id pres-1" \
          || fail "by-path-claude-$shape: the completing command is not the --copy form: $(grep '^completing-command: ' "$case_dir/stderr")"
        assert_present "$BP_COPY/.claude/settings.local.json" "by-path-claude-$shape: the settings file is gone"
        by_path_registered "$BP_CLONE" "$BP_COPY" || fail "by-path-claude-$shape: the copy is no longer registered"
        assert_absent "$case_dir/git-remove.log" "by-path-claude-$shape: git worktree remove was called"
        # The printed command is the whole retry: it is run as printed, from a shell with none of the
        # three root overrides, so it must carry the roots this run used (the fixture sets all three).
        command=$(sed -n 's/^completing-command: //p' "$case_dir/stderr")
        [ -n "$command" ] || fail "by-path-claude-$shape: no completing command was printed"
        for root in state data config; do
          printf -v want 'FM_%s_OVERRIDE=%q' "$(printf '%s' "$root" | tr '[:lower:]' '[:upper:]')" "$case_dir/$root"
          [[ "$command" == *" $want "* ]] || fail "by-path-claude-$shape: the completing command does not carry $want: $command"
        done
        rm -f "$case_dir/data/pres-1/nested-copy-preserved"
        rc=0
        by_path_run_printed "$case_dir" "$command" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        expect_code 0 "$rc" "by-path-claude-$shape: with the obstacle gone the printed command completes the copy: $(cat "$case_dir/stderr")"
        assert_absent "$BP_COPY" "by-path-claude-$shape: the copy was not removed"
        kept=$(find "$case_dir/data/pres-1/nested-copy-preserved" -type d -name files -print -quit 2>/dev/null)
        [ -n "$kept" ] || fail "by-path-claude-$shape: the printed command did not preserve under the data folder the refused run used"
        assert_equals 'unique settings' "$(cat "$kept/.claude/settings.local.json")" "by-path-claude-$shape: the retried preserve lost .claude/settings.local.json"
        assert_absent "$BP_HOME/data" "by-path-claude-$shape: the printed command wrote under the home's own data folder, not the run's" ;;
    esac
  done
  pass 'teardown --copy preserves .claude and .opencode whole and removes the copy, refuses when git does not ignore them, and keeps the copy when the preserve cannot publish'
}
# A home, state, data and config folder given relative to the directory a run starts in is printed in the
# completing command as the absolute folder it named, so the printed text works from any directory: run from
# another folder with none of the overrides, it completes against the folders the refused run used.
test_by_path_completing_command_names_the_absolute_roots_of_relative_roots() {
  local case_dir rc command want base root kept
  make_by_path_case by-path-relative-roots
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  base=$(cd "$case_dir" && pwd -P)
  mkdir -p "$BP_COPY/.claude" "$case_dir/data/pres-1" "$case_dir/elsewhere"
  printf 'unique settings\n' > "$BP_COPY/.claude/settings.local.json"
  printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'a file where the preserve parent must be a directory\n' > "$case_dir/data/pres-1/nested-copy-preserved"
  rc=0
  ( cd "$case_dir" && env FM_HOME=home FM_STATE_OVERRIDE=state FM_DATA_OVERRIDE=data FM_CONFIG_OVERRIDE=config \
    FM_ROOT_OVERRIDE="$case_dir/code-root" NM_HOME="$case_dir/nm" \
    PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$BP_COPY" --record-id pres-1 ) \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-relative-roots: a preserve that cannot publish must keep the copy: $(cat "$case_dir/stderr")"
  assert_grep 'could not be preserved' "$case_dir/stderr" 'by-path-relative-roots: no named reason'
  command=$(sed -n 's/^completing-command: //p' "$case_dir/stderr")
  [ -n "$command" ] || fail "by-path-relative-roots: no completing command: $(cat "$case_dir/stderr")"
  printf -v want ' FM_HOME=%q ' "$base/home"
  [[ "$command" == *"$want"* ]] || fail "by-path-relative-roots: the printed command does not name the absolute home$want: $command"
  for root in state data config; do
    printf -v want ' FM_%s_OVERRIDE=%q ' "$(printf '%s' "$root" | tr '[:lower:]' '[:upper:]')" "$base/$root"
    [[ "$command" == *"$want"* ]] || fail "by-path-relative-roots: the printed command does not name the absolute folder$want: $command"
  done
  case "$command" in *=state\ *|*=data\ *|*=config\ *|*FM_HOME=home\ *) fail "by-path-relative-roots: the printed command names a relative folder: $command" ;; esac
  rm -f "$case_dir/data/pres-1/nested-copy-preserved"
  rc=0
  by_path_run_printed "$case_dir" "$command" "$case_dir/elsewhere" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-relative-roots: the printed command failed from another folder: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-relative-roots: the copy was not removed'
  kept=$(find "$case_dir/data/pres-1/nested-copy-preserved" -type d -name files -print -quit 2>/dev/null)
  [ -n "$kept" ] || fail 'by-path-relative-roots: nothing was preserved under the data folder the refused run used'
  assert_equals 'unique settings' "$(cat "$kept/.claude/settings.local.json")" 'by-path-relative-roots: the preserved bytes differ'
  assert_equals '' "$(ls -A "$case_dir/elsewhere")" 'by-path-relative-roots: the printed command wrote into the folder it was run from'
  pass 'a teardown --copy completing command names absolute folders for relative roots and completes from another directory'
}
# A root reaches the completing command byte-exact or not at all. A data folder whose name ends in a newline
# is refused before any removal step ("data directory contains an invalid control byte"), so no completing
# command is printed and the reason is named. A config folder whose name ends in a newline reaches the
# preservation refusal: it is printed %q-quoted on one line, and the printed command, run from another
# directory, completes the copy.
test_by_path_completing_command_keeps_every_byte_of_a_root() {
  local case_dir rc command want rootnl root kept
  for root in data config; do
    make_by_path_case "by-path-root-bytes-$root"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    rootnl=$case_dir/$root-nl$'\n'
    mkdir -p "$BP_COPY/.claude" "$rootnl" "$case_dir/data/pres-1" "$case_dir/elsewhere"
    [ -d "$rootnl" ] && [ ! -e "$case_dir/$root-nl" ] || fail "by-path-root-bytes-$root: the fixture did not make a folder whose name ends in a newline"
    printf 'unique settings\n' > "$BP_COPY/.claude/settings.local.json"
    printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'a file where the preserve parent must be a directory\n' > "$case_dir/data/pres-1/nested-copy-preserved"
    rc=0
    if [ "$root" = data ]; then
      FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" \
        FM_DATA_OVERRIDE="$rootnl" FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" \
        PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$BP_COPY" --record-id pres-1 \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      [ "$rc" != 0 ] || fail "by-path-root-bytes-$root: a data folder holding a newline must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'data directory contains an invalid control byte' "$case_dir/stderr" "by-path-root-bytes-$root: the reason is not named"
      assert_no_grep 'completing-command:' "$case_dir/stderr" "by-path-root-bytes-$root: a completing command was printed for a root it cannot carry"
      by_path_assert_untouched "$case_dir" "by-path-root-bytes-$root"
      continue
    fi
    FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" \
      FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$rootnl" NM_HOME="$case_dir/nm" \
      PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$BP_COPY" --record-id pres-1 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-root-bytes-$root: a preserve that cannot publish must keep the copy: $(cat "$case_dir/stderr")"
    command=$(sed -n 's/^completing-command: //p' "$case_dir/stderr")
    [ -n "$command" ] || fail "by-path-root-bytes-$root: no completing command: $(cat "$case_dir/stderr")"
    [ "$(printf '%s\n' "$command" | wc -l | tr -d ' ')" = 1 ] || fail "by-path-root-bytes-$root: the completing command is not one line: $command"
    printf -v want ' FM_CONFIG_OVERRIDE=%q ' "$rootnl"
    [[ "$command" == *"$want"* ]] || fail "by-path-root-bytes-$root: the printed command does not name the exact config folder$want: $command"
    rm -f "$case_dir/data/pres-1/nested-copy-preserved"
    rc=0
    by_path_run_printed "$case_dir" "$command" "$case_dir/elsewhere" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-root-bytes-$root: the printed command failed: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-root-bytes-$root: the copy was not removed"
    kept=$(find "$case_dir/data/pres-1/nested-copy-preserved" -type d -name files -print -quit 2>/dev/null)
    [ -n "$kept" ] || fail "by-path-root-bytes-$root: nothing was preserved under the data folder the refused run used"
  done
  pass 'a teardown --copy completing command carries a root byte-exact, a final newline included, or prints none and names why'
}
# Whether a root is a different folder from its default is decided from one canonical spelling, not from how
# FM_HOME is spelled: with no override set, FM_HOME given with a trailing slash, two trailing slashes or a
# repeated slash inside prints only FM_HOME, and the printed command completes against the same folders.
test_by_path_completing_command_prints_no_override_for_any_spelling_of_a_default_home() {
  local spelling case_dir rc command home
  for spelling in trailing-slash double-trailing-slash inner-double-slash; do
    make_by_path_case "by-path-home-$spelling"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    case "$spelling" in
      trailing-slash) home=$BP_HOME/ ;;
      double-trailing-slash) home=$BP_HOME// ;;
      inner-double-slash) home=$case_dir//home ;;
    esac
    mkdir -p "$BP_COPY/.claude" "$BP_HOME/data/pres-1" "$BP_HOME/config"
    printf 'unique settings\n' > "$BP_COPY/.claude/settings.local.json"
    printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'a file where the preserve parent must be a directory\n' > "$BP_HOME/data/pres-1/nested-copy-preserved"
    rc=0
    env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$case_dir/code-root" NM_HOME="$case_dir/nm" \
      PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$BP_COPY" --record-id pres-1 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-home-$spelling: a preserve that cannot publish must keep the copy: $(cat "$case_dir/stderr")"
    command=$(sed -n 's/^completing-command: FM_FRICTION_OPERATION_ID=[^ ]* FM_FRICTION_EPISODE_ID=[^ ]* //p' "$case_dir/stderr")
    [ -n "$command" ] || fail "by-path-home-$spelling: no completing command: $(cat "$case_dir/stderr")"
    case "$command" in *OVERRIDE*) fail "by-path-home-$spelling: a default home printed an override: $command" ;; esac
    rm -f "$BP_HOME/data/pres-1/nested-copy-preserved"
    rc=0
    by_path_run_printed "$case_dir" "$command" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-home-$spelling: the printed command failed: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-home-$spelling: the copy was not removed"
    assert_present "$BP_HOME/data/pres-1/nested-copy-preserved" "by-path-home-$spelling: nothing was preserved under the home data folder"
  done
  pass 'a teardown --copy completing command prints no override for any spelling of a default home'
}
# A run whose state, data and config folders are the home's own defaults prints the completing command
# it always printed, with no root override on it; the same refusal under a home whose roots differ
# prints each differing root (test_by_path_preserves_claude_whole_and_removes_the_copy runs that text).
test_by_path_completing_command_prints_a_root_only_when_it_differs_from_the_home_default() {
  local case_dir rc command want
  make_by_path_case by-path-default-roots
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  mkdir -p "$BP_COPY/.claude" "$BP_HOME/data/pres-1" "$BP_HOME/config"
  printf 'unique settings\n' > "$BP_COPY/.claude/settings.local.json"
  printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'a file where the preserve parent must be a directory\n' > "$BP_HOME/data/pres-1/nested-copy-preserved"
  rc=0
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$BP_HOME" FM_ROOT_OVERRIDE="$case_dir/code-root" NM_HOME="$case_dir/nm" \
    PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$BP_COPY" --record-id pres-1 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-default-roots: a preserve that cannot publish must keep the copy: $(cat "$case_dir/stderr")"
  assert_grep 'could not be preserved' "$case_dir/stderr" 'by-path-default-roots: no named reason'
  command=$(sed -n 's/^completing-command: FM_FRICTION_OPERATION_ID=[^ ]* FM_FRICTION_EPISODE_ID=[^ ]* //p' "$case_dir/stderr")
  [ -n "$command" ] || fail "by-path-default-roots: no completing command: $(cat "$case_dir/stderr")"
  printf -v want 'FM_HOME=%q bash %q --copy %q --record-id %q' "$BP_HOME" "$ROOT/bin/fm-teardown.sh" "$BP_COPY" pres-1
  assert_equals "$want" "$command" 'by-path-default-roots: the printed command is not the one printed before roots were carried'
  case "$command" in *OVERRIDE*) fail "by-path-default-roots: a default root was printed as an override: $command" ;; esac
  rm -f "$BP_HOME/data/pres-1/nested-copy-preserved"
  rc=0
  by_path_run_printed "$case_dir" "$command" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-default-roots: the printed command completes the copy: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-default-roots: the copy was not removed'
  assert_present "$BP_HOME/data/pres-1/nested-copy-preserved" 'by-path-default-roots: nothing was preserved under the home data folder'
  pass 'a teardown --copy completing command prints a state, data or config root only when it differs from the home default'
}

teardown_test_cases=(
test_by_path_refuses_a_copy_whose_registration_is_held_by_a_link_that_cannot_be_checked
test_by_path_refuses_while_another_registration_is_held_by_a_link_that_cannot_be_checked
test_by_path_refuses_while_a_dot_named_registration_is_held_by_a_link_to_nothing
test_by_path_names_a_registration_whose_name_holds_a_newline
test_by_path_names_no_registration_when_the_listing_fails_after_partial_output
test_by_path_refuses_an_unregistered_nested_repository_under_the_copy
test_by_path_refuses_when_the_audit_record_cannot_be_written
test_by_path_exception_to_the_held_task_rule_judges_each_harm_row
test_by_path_exception_gives_an_unreadable_input_no_policy_row
test_by_path_exception_refusal_keeps_its_own_reason
test_by_path_refuses_a_bare_repository_holding_an_unpushed_commit_under_claude
test_by_path_preserves_claude_whole_and_removes_the_copy
test_by_path_completing_command_names_the_absolute_roots_of_relative_roots
test_by_path_completing_command_keeps_every_byte_of_a_root
test_by_path_completing_command_prints_no_override_for_any_spelling_of_a_default_home
test_by_path_completing_command_prints_a_root_only_when_it_differs_from_the_home_default
)
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
