# shellcheck shell=bash
# Shared fixtures for tests/fm-teardown-by-path*.test.sh.

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# make_by_path_case <name> [project|slot]: a home whose projects/ holds the case's
# project clone, and a clean worktree BP_COPY nested at .claude/worktrees/stray in
# the clone that registers it (BP_CLONE): the project clone itself, or a Treehouse
# pool slot of it. Sets BP_CASE, BP_HOME, BP_CLONE and BP_COPY, all canonical.
make_by_path_case() {
  local name=$1 shape=${2:-project} case_dir
  case_dir=$(make_case "$name")
  BP_CASE=$case_dir
  BP_HOME=$case_dir/home
  mkdir -p "$BP_HOME/state" "$BP_HOME/projects"
  ln -s "$case_dir/project" "$BP_HOME/projects/project"
  if [ "$shape" = slot ]; then
    mkdir -p "$case_dir/pool/1"
    git -C "$case_dir/project" worktree move "$case_dir/wt" "$case_dir/pool/1/project"
    printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' \
      "$case_dir/pool/1/project" > "$case_dir/pool/treehouse-state.json"
    BP_CLONE=$(cd "$case_dir/pool/1/project" && pwd -P)
  else
    BP_CLONE=$(cd "$case_dir/project" && pwd -P)
  fi
  BP_COPY=$BP_CLONE/.claude/worktrees/stray
  mkdir -p "${BP_COPY%/*}"
  git -C "$case_dir/project" worktree add -q -b fm/stray "$BP_COPY" main
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  by_path_git_logging "$case_dir"
  chmod +x "$case_dir/fakebin/treehouse"
}

# A git that records every `worktree remove` it is asked for in git-remove.log and
# then runs the real one: the removal the mode may make is counted, not assumed.
by_path_git_logging() {  # <case>
  cat > "$1/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" worktree remove "*) printf '%s\n' "\$*" >> "$1/git-remove.log" ;; esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$1/fakebin/git"
}

run_by_path() {  # <case> <teardown --copy arguments...>
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" \
    PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" "$TEARDOWN" --copy "$@"
}

# Runs a printed completing command exactly as printed, from a shell that sets none of the three root
# overrides: only the fixture's code root, nm home and fake tools are supplied, so a root the command
# does not carry is a root the run does not reach.
by_path_run_printed() {  # <case> <command text> [directory to run it from]
  ( cd "${3:-.}" && env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$1/code-root" NM_HOME="$1/nm" \
    PATH="$1/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" bash -c "$2" )
}

by_path_registered() {  # <clone> <copy>
  git -C "$1" worktree list --porcelain | grep -Fqx "worktree $2"
}

# The copy is exactly as the case left it: present, registered, at the same HEAD,
# no audit record written, and no pool return attempted.
by_path_assert_untouched() {  # <case> <label>
  assert_present "$BP_COPY" "$2: the copy was removed"
  by_path_registered "$BP_CLONE" "$BP_COPY" || fail "$2: the copy is no longer registered"
  assert_equals "$BP_HEAD" "$(git -C "$BP_COPY" rev-parse HEAD)" "$2: the copy's HEAD moved"
  assert_absent "$1/data/record-less-copy-removals.log" "$2: an audit record was written for a refused run"
  assert_absent "$1/treehouse.log" "$2: the provider was called"
  assert_absent "$1/git-remove.log" "$2: git worktree remove was called"
}

by_path_seed_backlog() {  # <case>
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$1/data/backlog.md"
}

# The recipe in fm-teardown.sh's header, with the record id naming the data directory.
by_path_record_bundle() {  # <case> <copy> <record-id> <bundle> [revision...]
  local case_dir=$1 copy=$2 id=$3 bundle=$4 digest tips
  shift 4
  mkdir -p "${bundle%/*}" "$case_dir/data/$id"
  git -C "$copy" bundle create "$bundle" "$@" 2>/dev/null || return 1
  git -C "$copy" bundle verify "$bundle" >/dev/null 2>&1 || return 1
  digest=$(shasum -a 256 "$bundle" | awk '{print $1}')
  tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)
  printf '%s\t%s\t%s\n' "$bundle" "$digest" "$tips" > "$case_dir/data/$id/preservation-bundles.tsv"
}

by_path_commit() {  # <copy>
  printf 'recoverable work\n' > "$1/work.txt"
  git -C "$1" add work.txt
  git -C "$1" commit -qm 'unpublished work'
}

# Waits until process <pid> holds a file at or under <path>, as lsof reports it.
by_path_wait_holder() {  # <pid> <path>
  fm_test_wait_until --while-alive "$1" -- by_path_holds "$1" "$2" || fail "process $1 never held $2"
}

by_path_holds() {  # <pid> <path>
  "$REAL_LSOF_FOR_TEST" -nP -w -p "$1" -Fn 2>/dev/null | grep -Fq "n$2"
}

# The d1 shape: a copy Vernant'"'"'s start_task_worktree.py created and locked. It goes through Vernant'"'"'s
# closeout driver, never a plain removal, and a live launcher or a refused plan leaves it untouched.
by_path_vernant_driver() {  # <case>: the closeout driver stand-in, in the clone that registers the copy
  local case_dir=$1 exclude
  exclude=$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)
  printf '%s\n' scripts/ >> "$exclude"
  mkdir -p "$BP_CLONE/scripts/git-stability"
  cat > "$BP_CLONE/scripts/git-stability/closeout_pr.py" <<SH
if [ "\${3:-}" != --execute-cleanup ]; then
  printf '%s|%s\n' "\$PWD" "\$*" >> "$case_dir/closeout-plan.log"
  case "\${FM_STUB_PLAN:-ok}" in refuse) echo '{"allowed": false, "reason": "stub_plan_refusal"}'; exit 3 ;; esac
  echo '{"allowed": true}'
  exit 0
fi
printf '%s|%s\n' "\$PWD" "\$*" >> "$case_dir/closeout.log"
git worktree unlock "\$2" && git worktree remove "\$2"
SH
  printf '#!/usr/bin/env bash\nexec bash "$@"\n' > "$case_dir/vernant-python"
  chmod +x "$case_dir/vernant-python"
}

by_path_locked() {  # <case> <launcher-pid>
  git -C "$1/project" worktree lock --reason "vernant-session-active owner=launcher:$2 launcher=$2" "$BP_COPY"
}

# A ps that answers the one launcher-liveness read `ps -p <pid> -o pid=` in the shape under test and
# passes every other ps call to the real one. The refused, error and diagnostic shapes are the answers
# of a sandbox that cannot run ps or a ps that failed; absent is the real answer for a process that is
# not there (status 1, nothing on either stream).
by_path_fake_launcher_ps() {  # <case> <pid> <refused|error|diagnostic|absent>
  cat > "$1/fakebin/ps" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-p $2 -o pid=" ]; then
  case "$3" in
    refused) echo 'ps: Operation not permitted' >&2; exit 126 ;;
    error) echo 'ps: cannot read the process table' >&2; exit 3 ;;
    diagnostic) echo 'ps: kern.proc.pid: Operation not permitted' >&2; exit 1 ;;
    absent) exit 1 ;;
  esac
fi
exec "$REAL_PS_FOR_TEST" "\$@"
SH
  chmod +x "$1/fakebin/ps"
}

# A python3 whose `fm-proc-info.py table pid` answer is a process table built here, never read from the
# real one (which reads only Darwin's sysctl, so on Linux it is empty): the test shell's own pid and pid 1,
# which leaves the live launcher out. It is the partial table a confined reader sees when the sandbox that
# refused ps also hides processes from it. Every other call goes to the real python3.
by_path_serve_partial_table() {  # <case>
  local real_python
  real_python=$(command -v python3)
  cat > "$1/fakebin/python3" <<SH
#!/usr/bin/env bash
for last; do :; done
if [ "\$#" -ge 3 ] && [ "\${@: -2:1}" = table ] && [ "\$last" = pid ]; then
  printf '%s\n' $$ 1
  exit 0
fi
exec "$real_python" "\$@"
SH
  chmod +x "$1/fakebin/python3"
}

# On every platform: the table the code under test is served is nonempty, lists only pids, lists at least
# one other live pid, and leaves the live launcher out, while the launcher itself is alive.
by_path_assert_partial_table() {  # <case> <launcher-pid> <label>
  local table pid listed other_live=
  table=$(PATH="$1/fakebin:$PATH" python3 "$ROOT/bin/fm-proc-info.py" table pid) || fail "$3: the served process table could not be read"
  [ -n "$table" ] || fail "$3: the served process table is empty"
  if printf '%s\n' "$table" | grep -qv '^[0-9][0-9]*$'; then fail "$3: the served process table holds a line that is not a pid"; fi
  if printf '%s\n' "$table" | grep -qx -- "$2"; then fail "$3: the served process table lists the live launcher"; fi
  for listed in $table; do
    [ "$listed" != "$2" ] || continue
    pid=$listed
    if kill -0 "$pid" 2>/dev/null; then other_live=$pid; fi
  done
  [ -n "$other_live" ] || fail "$3: the served process table lists no other live pid"
  kill -0 "$2" 2>/dev/null || fail "$3: the launcher is not alive"
}

# git whose worktree list always fails, everything else real: a clone whose registration list
# cannot be read.
by_path_git_unreadable_list() {  # <case>
  cat > "$1/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" worktree list "*) echo 'fatal: cannot read the worktree list' >&2; exit 128 ;; esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$1/fakebin/git"
}

# A registration held by a link whose target cannot be checked is hidden from git the way an unreadable
# one is: git leaves it out and exits 0. <shape> says which part is the link and why its target cannot
# be checked: gitdir-link-* is the registration's gitdir file, entry-link-* is the registration folder
# itself; *-dangling points at nothing (unreadable for any user), *-untraversable points into a folder
# with no search permission (<case>/sealed, mode 000 until the caller restores it). <kind> existing turns
# the registration <store>/<name> into the link; planted makes a new registration <name> out of it.
by_path_hide_registration() {  # <case> <store> <name> <shape> <existing|planted>
  local case_dir=${1:?} store=${2:?} name=${3:?} shape=${4:?} kind=${5:?}
  mkdir -p "$case_dir/sealed"
  case "$shape" in
    gitdir-link-dangling)
      [ "$kind" != planted ] || mkdir -p "$store/$name"
      rm -f "${store:?}/${name:?}/gitdir"
      ln -s "$case_dir/no-such-target" "$store/$name/gitdir" ;;
    gitdir-link-untraversable)
      [ "$kind" != planted ] || mkdir -p "$store/$name"
      if [ -e "$store/$name/gitdir" ]; then mv "$store/$name/gitdir" "$case_dir/sealed/gitdir"; else printf 'unread\n' > "$case_dir/sealed/gitdir"; fi
      ln -s "$case_dir/sealed/gitdir" "$store/$name/gitdir"
      chmod 000 "$case_dir/sealed" ;;
    entry-link-dangling)
      rm -rf "${store:?}/${name:?}"
      ln -s "$case_dir/no-such-target" "$store/$name" ;;
    entry-link-untraversable)
      if [ -d "$store/$name" ]; then mv "$store/$name" "$case_dir/sealed/entry"; else mkdir "$case_dir/sealed/entry"; fi
      ln -s "$case_dir/sealed/entry" "$store/$name"
      chmod 000 "$case_dir/sealed" ;;
    *) fail "by_path_hide_registration: unknown shape $shape" ;;
  esac
}

# The registration folder name of <copy> in <clone>'s store, found by its gitdir content.
by_path_registration_entry() {  # <clone> <copy>
  local obstacle entry=
  for obstacle in "$1/.git/worktrees"/*; do
    [ "$(cat "$obstacle/gitdir" 2>/dev/null)" = "$2/.git" ] && entry=${obstacle##*/}
  done
  [ -n "$entry" ] || return 1
  printf '%s\n' "$entry"
}

# The part the hide function made unreadable: the link itself.
by_path_hidden_part() {  # <store> <name> <shape>
  case "$3" in gitdir-*) printf '%s\n' "$1/$2/gitdir" ;; *) printf '%s\n' "$1/$2" ;; esac
}

# A bundle-held copy with the captain's call filed: the one fixture on which the by-path exception to
# the held-task rule is the only thing that lets the removal through. Sets BP_HEAD and BP_BUNDLE_CALL.
by_path_bundle_held_case() {  # <name> [project|slot]
  local case_dir tips
  make_by_path_case "$1" "${2:-project}"
  case_dir=$BP_CASE
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  by_path_record_bundle "$case_dir" "$BP_COPY" rec-1 "$case_dir/bundles/work.bundle" --all || fail 'cannot create the bundle fixture'
  tips=$(cut -f3 "$case_dir/data/rec-1/preservation-bundles.tsv")
  by_path_seed_backlog "$case_dir"
  run_captain_hold "$case_dir" hold bundle-call --owner captain --title 'bundle call' --repo project \
    --reason "Land or drop the unlanded commits of rec-1: preserved in bundle $case_dir/bundles/work.bundle, recorded tips $tips." >/dev/null \
    || fail 'cannot file the captain call'
}

# A git that runs <case>/plant.sh once, at the first `git bundle verify`: every check before the
# route's own bundle verification has passed by then, and the by-path exception is the next one, so
# harm made here is judged by the exception itself. It also logs every `worktree remove`.
by_path_plant_at_first_verify() {  # <case>
  cat > "$1/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" bundle verify "*)
    if [ ! -e "$1/planted" ]; then
      : > "$1/planted"
      bash "$1/plant.sh" >/dev/null 2>&1 </dev/null
    fi ;;
  *" worktree remove "*) printf '%s\n' "\$*" >> "$1/git-remove.log" ;;
esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$1/fakebin/git"
}

# plant.sh lines that start <command> in the background and wait for it to write its own pid to
# <case>/planted.pid, which it does once it holds the copy; the wait also ends if <command> exits first.
by_path_plant_process() {  # <case> <command>
  printf '%s &\n' "$2"
  # shellcheck disable=SC2016 # plant.sh, not this shell, expands $!.
  printf 'until [ -s %q ]; do kill -0 "$!" 2>/dev/null || break; sleep 0.05; done\n' "$1/planted.pid"
}
