# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-teardown-cleanup.test.sh (branch-ref folder restore).

# run_branch_dirs_teardown <name> [registry-line] [extra]: a landed pool-route ship teardown
# whose task branch is the only (or one of the) loose refs under refs/heads/fm.
# Prints the case dir; stdout and stderr are kept beside it.
run_branch_dirs_teardown() {
  local name=$1 registry=${2:-} extra=${3:-none} case_dir rc=0
  case_dir=$(make_case "$name")
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  [ -z "$registry" ] || printf '%s\n' "$registry" > "$case_dir/data/projects.md"
  case "$extra" in
    other) git -C "$case_dir/project" branch fm/other-task ;;
    packed) git -C "$case_dir/project" pack-refs --all --prune ;;
  esac
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  printf '%s\n' "$rc" > "$case_dir/rc"
  printf '%s\n' "$case_dir"
}

branch_dirs_clean_output() {  # <case-dir> <file>
  # The supervision guard's banner (lines opening with a bullet) depends on watcher timing, not on the delete.
  sed "s#$1#CASE#g" "$1/$2" | grep -v '^$' | grep -v '^●' || true
}

run_branch_dirs_link_teardown() {  # <name> <outside-dir>
  local name=$1 outside=$2 case_dir rc=0
  mkdir -p "$outside"
  case_dir=$(make_case "$name")
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  printf '%s\n' "- project [no-mistakes branch=team/fm/] - link fixture" > "$case_dir/data/projects.md"
  ln -s "$outside" "$case_dir/project/.git/refs/heads/team"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  printf '%s\n' "$rc" > "$case_dir/rc"
  printf '%s\n' "$case_dir"
}
