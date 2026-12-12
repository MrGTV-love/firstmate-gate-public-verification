#!/usr/bin/env bash
# Shared preservation-bundle fixture helpers for tests/fm-teardown-bundle*.test.sh.
# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# Bundle fixtures use only this suite's temporary repositories and data.
# The command sequence here is the supported recipe in fm-teardown.sh's header.
record_preservation_bundle() {  # <case> <copy> <bundle> [revision...]
  local case_dir=$1 copy=$2 bundle=$3 digest tips
  shift 3
  mkdir -p "${bundle%/*}" "$case_dir/data/task-x1"
  git -C "$copy" bundle create "$bundle" "$@" 2>/dev/null || return 1
  git -C "$copy" bundle verify "$bundle" >/dev/null 2>&1 || return 1
  digest=$(shasum -a 256 "$bundle" | awk '{print $1}')
  tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)
  printf '%s\t%s\t%s\n' "$bundle" "$digest" "$tips" > "$case_dir/data/task-x1/preservation-bundles.tsv"
  hold_bundle_call "$case_dir"
}

# The recipe's last step: the captain's land-or-drop call, held on <task-id>
# (task-x1 by default, seeded In flight when the case has no backlog yet), with
# a reason naming the recorded bundle and every recorded tip.
hold_bundle_call() {  # <case> [<task-id> <title>]
  local case_dir=$1 id=${2:-task-x1} record bundle tips
  local -a title=()
  [ -z "${3:-}" ] || title=(--title "$3")
  record="$case_dir/data/task-x1/preservation-bundles.tsv"
  bundle=$(cut -f1 "$record")
  tips=$(cut -f3 "$record")
  [ -f "$case_dir/data/backlog.md" ] || seed_backlog_in_flight "$case_dir"
  run_captain_hold "$case_dir" hold "$id" --owner captain ${title[@]+"${title[@]}"} \
    --reason "Land or drop the unlanded commits of task-x1: preserved in bundle $bundle, recorded tips $tips." >/dev/null
}

make_bundle_copy_case() {  # <name> [mode]
  make_nested_slot_case "$1" enclosing .claude/worktrees/bundled "${2:-no-mistakes}"
  printf 'recoverable work\n' > "$NESTED_COPY/work.txt"
  git -C "$NESTED_COPY" add work.txt
  git -C "$NESTED_COPY" commit -qm 'unpublished work'
  BUNDLE_PATH="$NESTED_CASE/bundles/work.bundle"
  record_preservation_bundle "$NESTED_CASE" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot create bundle fixture'
}
