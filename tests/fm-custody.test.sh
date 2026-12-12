#!/usr/bin/env bash
# bin/fm-custody.sh through its command line: prove's four answers on real
# repositories (an ancestor of the base, squash content, a pushed but unmerged
# commit, a held commit), hold's create-only refs and crash recovery, release,
# the one-time move of anchor and archive refs, and bin/fm-open-loops.sh reading
# the same verdicts from one shared fixture table.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-custody)
fm_git_identity
CUSTODY="$ROOT/bin/fm-custody.sh"

# A project clone with an origin, and a task copy (a worktree of the clone) on
# its own branch with one commit of its own.
make_world() {  # <name>
  W="$TMP_ROOT/$1"
  PROJ="$W/project"
  fm_git_init_commit "$PROJ"
  fm_git_add_origin "$PROJ" "$W/origin.git"
  git -C "$PROJ" fetch -q origin
  COPY="$W/copy"
  git -C "$PROJ" worktree add -qb "fm/$1" "$COPY"
  printf '%s\n' "$1" > "$COPY/work.txt"
  git -C "$COPY" add work.txt
  git -C "$COPY" commit -qm "work of $1"
  TIP=$(git -C "$COPY" rev-parse HEAD)
}

custody_refs() {  # <checkout> [<task>]
  git -C "$1" for-each-ref --format='%(refname) %(objectname)' "refs/fm/custody/${2:-}"
}

# Runs prove and keeps its output and exit status.
prove() {  # <args...>
  PROVE_RC=0
  PROVE_OUT=$(bash "$CUSTODY" prove "$@" 2>&1) || PROVE_RC=$?
}

# Fixture builders shared by the shell cases and the open-loops table.
fixture_landed_ancestor() {
  make_world "$1"
  git -C "$PROJ" merge -q --ff-only "fm/$1"
  git -C "$PROJ" push -q origin main
  git -C "$PROJ" fetch -q origin
}
fixture_landed_squash() {
  make_world "$1"
  git -C "$PROJ" merge -q --squash "fm/$1" >/dev/null
  git -C "$PROJ" commit -qm "squash $1"
  git -C "$PROJ" push -q origin main
  git -C "$PROJ" fetch -q origin
  ! git -C "$PROJ" merge-base --is-ancestor "$TIP" origin/main || fail "$1: the fixture is not a squash merge"
}
fixture_unproven() {
  make_world "$1"
  git -C "$COPY" push -q origin "fm/$1"
  git -C "$PROJ" fetch -q origin
}
fixture_held() {
  fixture_unproven "$1"
  bash "$CUSTODY" hold "$COPY" "$1" HEAD >/dev/null || fail "$1: hold failed"
}

test_landed_ancestor() {
  fixture_landed_ancestor ancestor
  prove "$COPY" ancestor HEAD
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = landed ] || fail "ancestor of the base: got rc=$PROVE_RC '$PROVE_OUT'"
  # A local-only delivery names its local default branch as the base.
  prove --base refs/heads/main "$COPY" ancestor HEAD
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = landed ] || fail "local base: got rc=$PROVE_RC '$PROVE_OUT'"
  prove --json --base refs/heads/main "$COPY" ancestor HEAD
  case "$PROVE_OUT" in *'"base":"refs/heads/main"'*) ;; *) fail "the JSON did not name the local base: $PROVE_OUT" ;; esac
  pass 'a commit the base contains proves landed, against origin or a named local base'
}

test_landed_squash() {
  fixture_landed_squash squash
  local objects
  objects=$(find "$(git -C "$PROJ" rev-parse --path-format=absolute --git-path objects)" -type f | wc -l)
  prove "$COPY" squash HEAD
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = landed ] || fail "squash content: got rc=$PROVE_RC '$PROVE_OUT'"
  [ "$objects" = "$(find "$(git -C "$PROJ" rev-parse --path-format=absolute --git-path objects)" -type f | wc -l)" ] \
    || fail 'prove wrote objects into the repository'
  pass 'a squash-merged commit proves landed by content, and prove writes no object'
}

test_unproven_pushed() {
  fixture_unproven pushed
  git -C "$PROJ" branch archive "$TIP"
  git -C "$PROJ" checkout -q -b advance origin/main
  printf 'base moved\n' > "$PROJ/base.txt"
  git -C "$PROJ" add base.txt
  git -C "$PROJ" commit -qm 'base moved'
  git -C "$PROJ" push -q origin advance:main
  git -C "$PROJ" fetch -q origin
  local objects
  objects=$(find "$(git -C "$PROJ" rev-parse --path-format=absolute --git-path objects)" -type f | wc -l)
  prove "$COPY" pushed HEAD
  [ "$objects" = "$(find "$(git -C "$PROJ" rev-parse --path-format=absolute --git-path objects)" -type f | wc -l)" ] \
    || fail 'prove of a divergent comparison wrote objects into the repository'
  [ "$PROVE_RC" = 1 ] && [ "$PROVE_OUT" = "unproven $TIP" ] || fail "pushed but unmerged: got rc=$PROVE_RC '$PROVE_OUT'"
  pass 'a pushed but unmerged commit proves unproven: a remote branch is not custody'
}

test_held_after_hold() {
  fixture_held held
  prove "$COPY" held HEAD
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = held ] || fail "after hold: got rc=$PROVE_RC '$PROVE_OUT'"
  # Custody lives in the shared ref store: the clone reads it too.
  prove "$PROJ" held "$TIP"
  [ "$PROVE_OUT" = held ] || fail "the clone did not read the worktree's custody: '$PROVE_OUT'"
  prove "$PROJ" other-task "$TIP"
  [ "$PROVE_OUT" = "unproven $TIP" ] || fail "another task's custody held this commit: '$PROVE_OUT'"
  pass 'after hold the commit proves held, in every checkout of the repository and only for its task'
}

test_parent_held_through_child() {
  fixture_unproven parent
  local parent child
  parent=$TIP
  git -C "$COPY" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m child
  child=$(git -C "$COPY" rev-parse HEAD)
  [ "$child" != "$parent" ] || fail 'the child commit equals its parent'
  bash "$CUSTODY" hold "$COPY" parent "$child" >/dev/null || fail 'holding the child failed'
  prove "$COPY" parent "$parent"
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = held ] || fail "parent of a held child: got rc=$PROVE_RC '$PROVE_OUT'"
  pass 'a parent commit proves held through its held child'
}

test_second_hold_adds_no_ref() {
  fixture_unproven twice
  local first second
  first=$(bash "$CUSTODY" hold "$COPY" twice HEAD) || fail 'first hold failed'
  second=$(bash "$CUSTODY" hold "$COPY" twice HEAD) || fail 'second hold failed'
  [ "$first" = "held refs/fm/custody/twice/$TIP" ] && [ "$first" = "$second" ] || fail "hold printed '$first' then '$second'"
  [ "$(custody_refs "$PROJ")" = "refs/fm/custody/twice/$TIP $TIP" ] || fail "custody after two holds: $(custody_refs "$PROJ")"
  pass 'a second hold of the same commit adds no ref'
}

# A git that dies with its caller right after update-ref writes the ref.
test_crash_between_write_and_check() {
  fixture_unproven crash
  local bin="$W/crashbin" real_git rc=0
  real_git=$(command -v git)
  mkdir -p "$bin"
  # shellcheck disable=SC2016 # The stub expands its own arguments.
  printf '#!/bin/sh\n"%s" "$@"; rc=$?\ncase " $* " in *" update-ref --no-deref refs/fm/custody/"*) kill -9 "$PPID" ;; esac\nexit $rc\n' \
    "$real_git" > "$bin/git"
  chmod +x "$bin/git"
  # The second command keeps the subshell from exec-ing hold, so the kill report goes to /dev/null too.
  (PATH="$bin:$PATH" bash "$CUSTODY" hold "$COPY" crash HEAD; exit "$?") >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || fail 'the injected crash did not stop hold'
  [ "$(custody_refs "$PROJ")" = "refs/fm/custody/crash/$TIP $TIP" ] || fail "the crash left custody as: $(custody_refs "$PROJ")"
  prove "$COPY" crash HEAD
  [ "$PROVE_OUT" = held ] || fail "after the crash prove read '$PROVE_OUT'"
  bash "$CUSTODY" hold "$COPY" crash HEAD >/dev/null || fail 'hold after the crash failed'
  [ "$(custody_refs "$PROJ" | wc -l | tr -d ' ')" = 1 ] || fail 'the hold rerun added a ref'
  pass 'a crash between update-ref and its check still reads held, and the rerun completes with one ref'
}

test_migration_once() {
  fixture_unproven migrate
  local short archived before
  short=$(git -C "$PROJ" rev-parse --short "$TIP")
  git -C "$PROJ" update-ref "refs/fm/anchor/migrate-$short" "$TIP"
  git -C "$COPY" commit -q --allow-empty -m 'pipeline head'
  archived=$(git -C "$COPY" rev-parse HEAD)
  git -C "$PROJ" branch "archive/migrate-pipeline-${archived:0:8}" "$archived"
  stray=$([ "${TIP:0:4}" = 0000 ] && echo ffff || echo 0000)
  git -C "$PROJ" update-ref "refs/fm/anchor/stray-$stray" "$TIP"
  prove "$PROJ" migrate "$TIP" "$archived"
  [ "$PROVE_OUT" = held ] || fail "anchored and archived commits did not prove held after migration: '$PROVE_OUT'"
  [ "$(custody_refs "$PROJ")" = "$(printf 'refs/fm/custody/migrate/%s %s\n' "$TIP" "$TIP" "$archived" "$archived" | LC_ALL=C sort)" ] \
    || fail "custody after migration: $(custody_refs "$PROJ")"
  ! git -C "$PROJ" rev-parse --verify --quiet "refs/fm/anchor/migrate-$short" >/dev/null || fail 'the anchor was not moved'
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/archive/migrate-pipeline-${archived:0:8}" >/dev/null \
    || fail 'the archive branch no-mistakes binds was deleted'
  git -C "$PROJ" rev-parse --verify --quiet "refs/fm/anchor/stray-$stray" >/dev/null || fail 'a ref that names no task commit was moved'
  before=$(git -C "$PROJ" for-each-ref --format='%(refname) %(objectname)')
  git -C "$PROJ" update-ref "refs/fm/anchor/late-$short" "$TIP"
  bash "$CUSTODY" hold "$COPY" migrate HEAD >/dev/null || fail 'hold after migration failed'
  prove "$PROJ" late "$TIP"
  [ "$PROVE_OUT" = "unproven $TIP" ] || fail "a second migration ran: '$PROVE_OUT'"
  [ "$(git -C "$PROJ" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/fm/anchor/late-')" = "$before" ] \
    || fail 'a later call changed a ref'
  pass 'anchor and archive refs move into custody exactly once; archive branches stay for no-mistakes'
}

test_release() {
  fixture_held release
  local landed_tip data="$W/data" out rc=0
  git -C "$PROJ" checkout -q -b other
  printf 'landed\n' > "$PROJ/landed.txt"
  git -C "$PROJ" add landed.txt
  git -C "$PROJ" commit -qm landed
  landed_tip=$(git -C "$PROJ" rev-parse HEAD)
  bash "$CUSTODY" hold "$PROJ" release HEAD >/dev/null || fail 'hold of the second commit failed'
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" merge -q --squash other >/dev/null
  git -C "$PROJ" commit -qm 'squash other'
  git -C "$PROJ" push -q origin main
  git -C "$PROJ" fetch -q origin
  out=$(bash "$CUSTODY" release "$PROJ" release) || fail "release failed: $out"
  [ "$(custody_refs "$PROJ")" = "refs/fm/custody/release/$TIP $TIP" ] || fail "release kept: $(custody_refs "$PROJ")"
  case "$out" in *"released refs/fm/custody/release/$landed_tip"*"kept refs/fm/custody/release/$TIP"*|*"kept refs/fm/custody/release/$TIP"*"released refs/fm/custody/release/$landed_tip"*) ;;
    *) fail "release printed: $out" ;; esac
  mkdir -p "$W/state" "$data/release"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$W/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$data/backlog.md"
  rc=0
  out=$(FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release 2>&1) || rc=$?
  [ "$rc" = 1 ] && [ -n "$(custody_refs "$PROJ")" ] || fail "release --dropped of an absent row without the captain's words: rc=$rc, $out"
  printf 'drop it\n' > "$data/release/captain-drop.md"
  tasks-axi add release 'item' --kind ship --file "$data/backlog.md" >/dev/null || fail 'could not file the task'
  local state
  for state in queued in_flight; do
    [ "$state" = queued ] || tasks-axi start release --file "$data/backlog.md" >/dev/null || fail 'could not start the task'
    rc=0
    FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release >/dev/null 2>&1 || rc=$?
    [ "$rc" = 1 ] && [ -n "$(custody_refs "$PROJ")" ] || fail "release --dropped of a $state task with retained words: rc=$rc"
  done
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' '- [x] release - item (kind: ship) (done 2026-12-07)' \
    '  Historical captain disposition: dropped' > "$data/backlog.md"
  rc=0
  FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] && [ -n "$(custody_refs "$PROJ")" ] || fail "release --dropped of a done row whose drop was retired: rc=$rc"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' '- [x] release - item (kind: ship) (done 2026-12-07)' \
    '  note \ndropped' > "$data/backlog.md"
  rc=0
  FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] && [ -n "$(custody_refs "$PROJ")" ] || fail "release --dropped of a body holding a literal backslash-n dropped: rc=$rc"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' '- [x] release - item (kind: ship) (done 2026-12-07)' \
    '    dropped  ' > "$data/backlog.md"
  FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release >/dev/null || fail 'release --dropped failed'
  [ -z "$(custody_refs "$PROJ")" ] || fail "release --dropped kept: $(custody_refs "$PROJ")"
  git -C "$PROJ" symbolic-ref refs/fm/custody/release/evil refs/heads/main
  rc=0
  FM_STATE_OVERRIDE="$W/state" FM_DATA_OVERRIDE="$data" bash "$CUSTODY" release --dropped "$PROJ" release >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || fail 'release --dropped accepted a symbolic custody ref'
  git -C "$PROJ" rev-parse --verify --quiet refs/heads/main >/dev/null || fail 'release followed a symbolic custody ref and deleted main'
  git -C "$PROJ" update-ref -d --no-deref refs/fm/custody/release/evil
  git -C "$PROJ" symbolic-ref "refs/fm/custody/release/$(git -C "$PROJ" rev-parse main)" refs/heads/main
  rc=0
  bash "$CUSTODY" hold "$PROJ" release main >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || fail 'hold accepted a symbolic custody ref as its record'
  git -C "$PROJ" update-ref -d --no-deref "refs/fm/custody/release/$(git -C "$PROJ" rev-parse main)"
  git -C "$PROJ" symbolic-ref "refs/fm/custody/release/$(git -C "$PROJ" rev-parse main)" refs/heads/never-made
  rc=0
  bash "$CUSTODY" hold "$PROJ" release main >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || fail 'hold accepted a dangling symbolic custody ref'
  ! git -C "$PROJ" rev-parse --verify --quiet refs/heads/never-made >/dev/null || fail 'hold followed a dangling symbolic ref and created its branch'
  prove "$PROJ" release "$TIP"
  [ "$PROVE_RC" = 2 ] || fail "prove with a dangling symbolic custody ref: rc=$PROVE_RC '$PROVE_OUT'"
  git -C "$PROJ" update-ref -d --no-deref "refs/fm/custody/release/$(git -C "$PROJ" rev-parse main)"
  local common
  common=$(git -C "$PROJ" rev-parse --path-format=absolute --git-common-dir)
  mkdir -p "$common/refs/fm/custody/release"
  ln -s "$common/refs/heads/main" "$common/refs/fm/custody/release/$TIP"
  prove "$PROJ" release "$TIP"
  [ "$PROVE_RC" = 2 ] || fail "prove with a custody ref that is a filesystem link: rc=$PROVE_RC '$PROVE_OUT'"
  rm "$common/refs/fm/custody/release/$TIP"
  git -C "$PROJ" branch tipbranch "$TIP"
  ln -s "$common/refs/heads/tipbranch" "$common/refs/fm/custody/release/$TIP"
  rc=0
  bash "$CUSTODY" hold "$PROJ" release "$TIP" >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || fail 'hold accepted a custody ref that is a filesystem link'
  rm "$common/refs/fm/custody/release/$TIP"
  git -C "$PROJ" branch -D tipbranch >/dev/null
  git -C "$PROJ" update-ref refs/fm/custody/release "$TIP"
  prove "$PROJ" release "$TIP"
  [ "$PROVE_RC" = 2 ] || fail "prove with a direct ref at the task prefix itself: rc=$PROVE_RC '$PROVE_OUT'"
  git -C "$PROJ" update-ref -d refs/fm/custody/release
  bash "$CUSTODY" hold "$PROJ" release "$TIP" >/dev/null || fail 'hold before packing failed'
  git -C "$PROJ" pack-refs --all
  [ ! -e "$common/refs/fm/custody/release/$TIP" ] || fail 'the held ref was not packed'
  prove "$PROJ" release "$TIP"
  [ "$PROVE_RC" = 0 ] && [ "$PROVE_OUT" = held ] || fail "a packed custody ref: rc=$PROVE_RC '$PROVE_OUT'"
  mkdir -p "$common/refs/fm/custody/release"
  git -C "$PROJ" rev-parse main > "$common/refs/fm/custody/release/$TIP"
  prove "$PROJ" release "$TIP"
  [ "$PROVE_RC" = 2 ] || fail "a loose ref shadowing a packed custody ref: rc=$PROVE_RC '$PROVE_OUT'"
  rm "$common/refs/fm/custody/release/$TIP"
  git -C "$PROJ" update-ref -d "refs/fm/custody/release/$TIP"
  pass 'release deletes only landed custody refs, and every ref after a retained captain drop'
}

test_unknown() {
  fixture_unproven unknown
  prove "$COPY" unknown no-such-ref
  [ "$PROVE_RC" = 2 ] && [ "${PROVE_OUT%% *}" = unknown ] || fail "an unresolvable tip: got rc=$PROVE_RC '$PROVE_OUT'"
  prove --base refs/heads/no-such-base "$COPY" unknown HEAD
  [ "$PROVE_RC" = 2 ] && [ "${PROVE_OUT%% *}" = unknown ] || fail "an unreadable base: got rc=$PROVE_RC '$PROVE_OUT'"
  local task
  for task in 'bad/task' 'a..b' 'x.lock'; do
    prove "$COPY" "$task" HEAD
    [ "$PROVE_RC" = 2 ] || fail "invalid task id $task: got rc=$PROVE_RC '$PROVE_OUT'"
    # A slash would make two components; the other ids are ones Git itself refuses.
    [ "$task" = bad/task ] || ! git check-ref-format "refs/fm/custody/$task/x" || fail "fixture task id $task is a valid ref"
  done
  pass 'an unreadable tip, base or task id proves unknown, never landed'
}

# One table, two readers: each fixture's shell verdict and the unlanded_commit
# row bin/fm-open-loops.sh derives from prove --json.
test_open_loops_agrees() {
  local home="$TMP_ROOT/ol-home" code="$TMP_ROOT/ol-code" name kind verdict tasks='' sep=''
  local table='landed_ancestor:t-ancestor:landed
landed_squash:t-squash:landed
unproven:t-unproven:unproven
held:t-held:held'
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  cp -R "$ROOT/bin" "$code"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$code/fm-peek.sh"
  # shellcheck disable=SC2016 # The stub expands its own arguments.
  printf '#!/usr/bin/env bash\n[ "$1" = --home-input ] || exit 2\ncat "$FM_HOME/snapshot.json"\n' > "$code/fm-fleet-snapshot.sh"
  chmod +x "$code/fm-peek.sh" "$code/fm-fleet-snapshot.sh"
  while IFS=: read -r kind name verdict; do
    "fixture_$kind" "$name"
    prove "$COPY" "$name" HEAD
    [ "${PROVE_OUT%% *}" = "$verdict" ] || fail "$name: the shell predicate read '$PROVE_OUT', the table says $verdict"
    tasks+="$sep{\"id\":\"$name\",\"kind\":\"ship\",\"project\":\"$PROJ\",\"branch\":\"fm/$name\",\"backend\":\"tmux\","
    tasks+="\"current_state\":{\"state\":\"working\",\"source\":\"pane\"},\"endpoint\":{\"exists\":true,\"agent_alive\":\"alive\",\"target\":\"$name\"},"
    tasks+="\"pr\":{\"url\":null},\"paths\":{\"worktree\":{\"path\":\"$COPY\"}},\"hints\":{}}"
    sep=,
  done <<< "$table"
  # The held copy is gone: custody alone keeps its commit, and the row must stay.
  fixture_held t-gone
  git -C "$PROJ" worktree remove --force "$COPY" || fail "t-gone: the copy could not be removed"
  [ ! -e "$COPY" ] || fail "t-gone: the copy is still present"
  prove "$PROJ" t-gone
  [ "$PROVE_OUT" = held ] || fail "t-gone: the shell predicate read '$PROVE_OUT'"
  tasks+=",{\"id\":\"t-gone\",\"kind\":\"ship\",\"project\":\"$PROJ\",\"branch\":\"fm/t-gone\",\"backend\":\"tmux\","
  tasks+="\"current_state\":{\"state\":\"working\",\"source\":\"pane\"},\"endpoint\":{\"exists\":true,\"agent_alive\":\"alive\",\"target\":\"t-gone\"},"
  tasks+="\"pr\":{\"url\":null},\"paths\":{\"worktree\":{\"path\":\"$COPY\"}},\"hints\":{}}"
  printf '{"schema":"fm-fleet-home-input.v1","tasks":[%s],"backlog":{"present":true,"records":[]}}\n' "$tasks" > "$home/snapshot.json"
  local report
  report=$(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$home" NM_HOME="$TMP_ROOT/nm" "$code/fm-open-loops.sh" --json) || fail "fm-open-loops.sh failed: $report"
  printf '%s' "$report" | python3 -c '
import json, sys
report = json.load(sys.stdin)
rows = {r["subject"]: r for r in report["rows"] if r["category"] == "unlanded_commit"}
assert report["complete"] is True, report
table = {"t-ancestor": "landed", "t-squash": "landed", "t-unproven": "unproven", "t-held": "held", "t-gone": "held"}
for subject, verdict in table.items():
    row = rows.get(subject)
    if verdict == "landed":
        assert row is None, (subject, row)
    else:
        assert row is not None, (subject, "no unlanded_commit row", sorted(rows))
        assert ("held in custody" in row["evidence"]) == (verdict == "held"), (subject, row["evidence"])
' || fail 'fm-open-loops.sh disagrees with the shell predicate on the shared table'
  pass 'the open-loops reader and the shell predicate agree on one fixture table, and a held commit is never silent'
}

fm_test_run_cases \
  test_landed_ancestor test_landed_squash test_unproven_pushed test_held_after_hold test_parent_held_through_child \
  test_second_hold_adds_no_ref test_crash_between_write_and_check test_migration_once \
  test_release test_unknown test_open_loops_agrees -- "$@"
