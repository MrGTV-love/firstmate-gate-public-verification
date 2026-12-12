#!/usr/bin/env bash
# fm-custody.sh - the one custody record and the one predicate that says whether
# a task's commits may lose their copy.
#
# Sourced or executed:
#   fm-custody.sh prove [--json] [--base <ref>] <checkout> <task> [<ref>...]
#   fm-custody.sh hold <checkout> <task> <ref>...
#   fm-custody.sh release [--dropped] [--base <ref>] <checkout> <task>
#
# <checkout> is any checkout of the task's repository: the project clone or one
# of its worktrees, which share one ref store. <task> is the task id. Each <ref>
# is anything `git rev-parse` resolves to a commit in <checkout>, such as HEAD,
# a branch or a SHA.
#
# The record: refs/fm/custody/<task>/<sha> names commit <sha>, created only
# with `git update-ref <ref> <sha> ""`, so a ref is never moved, and only
# release deletes one. A commit is held when some custody ref of <task>
# contains it.
#
# prove reads only the base ref, the task's custody refs and the one content
# rule (bin/fm-task-copy-lib.sh fm_task_copy_content_in_resolved): a tip is
# landed when the base contains it or merging it into the base leaves the base's
# tree unchanged, which covers squash and rebase merges. merge-tree writes into
# a temporary object directory, so proving itself writes nothing; but the first
# call of any subcommand against a repository runs the one-time migration below,
# which writes custody refs, deletes anchor refs and sets a config key.
# The base is origin's remote-tracking default branch when <checkout> has an
# origin and its local default branch otherwise
# (fm_task_copy_resolve_default, never fetched here), or the ref --base names.
# With no <ref>, prove proves every custody ref of <task>. It prints one line:
#   landed                every tip is landed;                       exit 0
#   held                  every tip is landed or held, one is held;  exit 0
#   unproven <sha>...     these tips are neither;                    exit 1
#   unknown <why>         the base or a tip could not be read;       exit 2
# Exit 0 is the only answer that lets a copy go. --json prints instead one
# object: verdict, why, base, the tips with each one's state, and the task's
# custody refs with whether each is landed, so a reader that proves a copy also
# sees every held commit of the task.
#
# hold writes one custody ref per tip and verifies it. A second hold of the same
# commit finds its ref and adds none; a hold that died between the write and the
# check leaves a ref prove already reads as held, and running hold again
# completes it. It prints `held <custody-ref>` per tip; exit 0, or 1 when a tip
# cannot be resolved or its ref cannot be written or verified.
#
# release deletes each custody ref of <task> whose commit is landed by prove's
# rule and keeps the rest; with --dropped it deletes them all, only when the
# captain's drop of <task> is retained at <data>/<task>/captain-drop.md
# (bin/fm-backlog-transition-lib.sh fm_backlog_drop_words_file_valid; <data> is
# FM_DATA_OVERRIDE, else $FM_HOME/data). Each deletion names the commit it
# expects, so a concurrent change refuses it. It prints `released <ref>` or
# `kept <ref>` per ref; exit 0, 1 when a deletion failed or the drop is not
# retained, 2 when the base cannot be read.
#
# Migration: the first call against a repository moves the two earlier
# preservation records into custody, once. Each refs/fm/anchor/<task>-<short>
# ref is held under <task> and then deleted. Each
# refs/heads/archive/<task>-(submitted|pipeline)-<8 hex> branch is held under
# <task> and kept, because no-mistakes binds a custody-return archive only by
# that branch name and bin/fm-teardown.sh still reaps them. The repository's
# config key fm.custodyMigrated records that it ran; a failed migration leaves
# it unset and the call fails, prove with `unknown`.
#
# Exit 64 is a usage error.

FM_CUSTODY_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_CUSTODY_NS=refs/fm/custody

# A task id as Firstmate names them that is also one ref name component: no
# ".." and no trailing ".lock" (git check-ref-format's rules for it).
fm_custody_task_valid() {  # <task>
  [[ "$1" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}$ ]] || return 1
  case "$1" in *..*|*.lock) return 1 ;; esac
}

# Lists "<refname><TAB><sha>" for every ref under the given prefixes. Git skips
# an unreadable loose-ref directory and still exits 0, so the loose directories
# are walked first and the listing fails when any cannot be read.
fm_custody_list() {  # <checkout> <prefix>...
  local checkout=$1 out
  fm_custody_direct "$@" || return 1
  shift
  out=$(git -C "$checkout" for-each-ref --format='%(refname)%09%(objectname)%09%(symref)' "$@" 2>/dev/null) || return 1
  printf '%s\n' "$out" | awk -F'\t' '$1 == "" { next } $3 != "" { bad = 1; next } { print $1 "\t" $2 } END { exit bad }'
}

# Fails when a loose path under a prefix cannot be read, or is anything but a
# real directory or direct ref file: a filesystem link, a dangling or live
# symbolic ref file, or a file standing at the prefix itself. for-each-ref
# omits some of these, so the walk is the boundary.
fm_custody_direct() {  # <checkout> <prefix>...
  local checkout=$1 common prefix found
  shift
  common=$(git -C "$checkout" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  for prefix in "$@"; do
    [ ! -L "$common/$prefix" ] || return 1
    case "$prefix" in "$FM_CUSTODY_NS"/*) ! git -C "$checkout" show-ref --verify --quiet "$prefix" || return 1 ;; esac
    case "$prefix" in
      "$FM_CUSTODY_NS"|"$FM_CUSTODY_NS"/*)
        [ ! -f "$common/packed-refs" ] || while read -r oid name; do
          [ ! -e "$common/$name" ] || [ "$(cat "$common/$name" 2>/dev/null)" = "$oid" ] || return 1
        done < <(awk -v p="$prefix" '$2 == p || index($2, p "/") == 1 { print $1, $2 }' "$common/packed-refs")
        ;;
    esac
    [ -e "$common/$prefix" ] || continue
    if [ ! -d "$common/$prefix" ]; then
      grep -q '^ref:' "$common/$prefix" 2>/dev/null && return 1
      continue
    fi
    find "$common/$prefix" -type d >/dev/null 2>&1 || return 1
    found=$(find "$common/$prefix" -type l 2>/dev/null) && [ -z "$found" ] || return 1
    found=$(find "$common/$prefix" -type f -exec grep -l '^ref:' {} + 2>/dev/null) || true
    [ -z "$found" ] || return 1
  done
}

# A custody ref of <task> that contains <sha>, empty when none.
fm_custody_holder() {  # <checkout> <task> <sha>
  local out
  fm_custody_list "$1" "$FM_CUSTODY_NS/$2" >/dev/null || return 1
  out=$(git -C "$1" for-each-ref --contains "$3" --format='%(refname)' "$FM_CUSTODY_NS/$2/" 2>/dev/null) || return 1
  printf '%s\n' "$out" | awk 'NF { print; exit }'
}

# Moves the anchor and archive refs of every task into custody, once per
# repository (see the header).
fm_custody_migrate() {  # <checkout>
  local checkout=$1 name sha task
  [ "$(git -C "$checkout" config --bool --get fm.custodyMigrated 2>/dev/null)" != true ] || return 0
  local rows
  rows=$(fm_custody_list "$checkout" refs/fm/anchor refs/heads/archive) || return 1
  while IFS=$'\t' read -r name sha; do
    [ -n "$name" ] || continue
    case "$name" in
      refs/fm/anchor/*)
        task=${name#refs/fm/anchor/}
        [[ "$task" =~ ^(.+)-([0-9a-f]{4,64})$ ]] || continue
        task=${BASH_REMATCH[1]}
        case "$sha" in "${BASH_REMATCH[2]}"*) ;; *) continue ;; esac
        fm_custody_task_valid "$task" || continue
        fm_custody_write "$checkout" "$task" "$sha" || return 1
        git -C "$checkout" update-ref --no-deref -d "$name" "$sha" || return 1
        ;;
      refs/heads/archive/*)
        task=${name#refs/heads/archive/}
        [[ "$task" =~ ^(.+)-(submitted|pipeline)-[0-9a-f]{8}$ ]] || continue
        task=${BASH_REMATCH[1]}
        fm_custody_task_valid "$task" || continue
        fm_custody_write "$checkout" "$task" "$sha" || return 1
        ;;
    esac
  done <<<"$rows"
  git -C "$checkout" config --bool fm.custodyMigrated true
}

# Creates refs/fm/custody/<task>/<sha> at <sha> and verifies it, or finds it
# already there. FM_CUSTODY_REF names the ref.
FM_CUSTODY_REF=
fm_custody_write() {  # <checkout> <task> <sha>
  local current common path component
  FM_CUSTODY_REF="$FM_CUSTODY_NS/$2/$3"
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  path=$common
  for component in refs fm custody "$2" "$3"; do
    path=$path/$component
    [ ! -L "$path" ] || return 1
  done
  ! git -C "$1" symbolic-ref --quiet "$FM_CUSTODY_REF" >/dev/null 2>&1 || return 1
  # A concurrent hold may create the ref first; the check below reads either.
  git -C "$1" rev-parse --verify --quiet "$FM_CUSTODY_REF" >/dev/null 2>&1 \
    || git -C "$1" update-ref --no-deref "$FM_CUSTODY_REF" "$3" "" 2>/dev/null || true
  [ ! -L "$path" ] || return 1
  ! git -C "$1" symbolic-ref --quiet "$FM_CUSTODY_REF" >/dev/null 2>&1 || return 1
  current=$(git -C "$1" rev-parse --verify --quiet "$FM_CUSTODY_REF" 2>/dev/null) && [ "$current" = "$3" ]
}

# The remote default branch an origin-backed checkout compares with: origin/HEAD
# when its target is tracked, else the one of main and master that is tracked,
# and a failure when neither or both are. Prints nothing without an origin, so
# the local default rule applies.
fm_custody_default_name() {  # <checkout>
  local ref branch found=''
  git -C "$1" remote get-url origin >/dev/null 2>&1 || return 0
  ref=$(git -C "$1" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
  case "$ref" in
    refs/remotes/origin/?*)
      if git -C "$1" show-ref --verify --quiet "$ref"; then
        printf '%s\n' "${ref#refs/remotes/origin/}"
        return 0
      fi
      ;;
  esac
  for branch in main master; do
    if git -C "$1" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      [ -z "$found" ] || return 1
      found=$branch
    fi
  done
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

# Resolves the base prove compares with into the FM_TASK_COPY_DEFAULT_* globals.
fm_custody_base() {  # <checkout> [<ref>]
  local name
  if [ -z "${2:-}" ]; then
    name=$(fm_custody_default_name "$1") || return 1
    fm_task_copy_resolve_default "$1" "$1" "$name" no-fetch
    return
  fi
  FM_TASK_COPY_DEFAULT_REF=
  FM_TASK_COPY_DEFAULT_COMMIT=$(git -C "$1" rev-parse --verify --quiet "$2^{commit}" 2>/dev/null) || return 1
  FM_TASK_COPY_DEFAULT_TREE=$(git -C "$1" rev-parse --verify --quiet "$FM_TASK_COPY_DEFAULT_COMMIT^{tree}" 2>/dev/null) || return 1
  FM_TASK_COPY_MERGE_DRIVERS=$(git -C "$1" config --name-only --get-regexp '^merge\..*\.driver$' 2>/dev/null) \
    || [ "$?" = 1 ] || return 1
  FM_TASK_COPY_DEFAULT_REF=$(git -C "$1" rev-parse --verify --quiet --symbolic-full-name "$2" 2>/dev/null) || true
  [ -n "$FM_TASK_COPY_DEFAULT_REF" ] || FM_TASK_COPY_DEFAULT_REF=$2
}

# 0 landed, 1 not landed, 2 the comparison could not be made. Needs
# fm_custody_base and fm_custody_store first; merge-tree writes into a scratch
# object directory made on first use, which fm_custody_scratch_drop removes.
FM_CUSTODY_STORE=
FM_CUSTODY_OBJECTS=
fm_custody_landed() {  # <checkout> <sha>
  git -C "$1" merge-base --is-ancestor "$2" "$FM_TASK_COPY_DEFAULT_COMMIT" 2>/dev/null && return 0
  [ -n "$FM_CUSTODY_OBJECTS" ] || FM_CUSTODY_OBJECTS=$(mktemp -d "${TMPDIR:-/tmp}/fm-custody-objects.XXXXXX") || return 2
  GIT_OBJECT_DIRECTORY=$FM_CUSTODY_OBJECTS GIT_ALTERNATE_OBJECT_DIRECTORIES=$FM_CUSTODY_STORE \
    fm_task_copy_content_in_resolved "$1" "$2" && return 0
  [ -z "$FM_TASK_COPY_UNASKED" ] || return 2
  return 1
}

fm_custody_json_string() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}

# The repository's object store, which also proves <checkout> is a checkout.
fm_custody_store() {  # <checkout>
  FM_CUSTODY_STORE=$(git -C "$1" rev-parse --path-format=absolute --git-path objects 2>/dev/null) && [ -n "$FM_CUSTODY_STORE" ]
}

fm_custody_scratch_drop() {
  [ -z "$FM_CUSTODY_OBJECTS" ] || rm -rf -- "$FM_CUSTODY_OBJECTS"
  FM_CUSTODY_OBJECTS=
}

fm_custody_unknown() {  # <json> <why>
  if [ "$1" = 1 ]; then
    printf '{"verdict":"unknown","why":%s,"base":null,"tips":[],"custody":[]}\n' "$(fm_custody_json_string "$2")"
  else
    printf 'unknown %s\n' "$2"
  fi
  return 2
}

fm_custody_prove() {  # [--json] [--base <ref>] <checkout> <task> [<ref>...]
  local json=0 base_ref='' checkout task arg sha name rc verdict=landed why='' unproven=''
  local tips_json='' custody_json='' sep='' state custody_rows='' holder
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --base) [ "$#" -ge 2 ] || return 64; base_ref=$2; shift 2 ;;
      *) break ;;
    esac
  done
  [ "$#" -ge 2 ] || return 64
  checkout=$1 task=$2
  shift 2
  fm_custody_task_valid "$task" || { fm_custody_unknown "$json" "task id $task is not a valid custody name"; return; }
  fm_custody_store "$checkout" || { fm_custody_unknown "$json" "$checkout is not a Git checkout"; return; }
  fm_custody_migrate "$checkout" || { fm_custody_unknown "$json" "the earlier anchor and archive refs could not be moved into custody"; return; }
  fm_custody_base "$checkout" "$base_ref" || { fm_custody_unknown "$json" "the base ${base_ref:-default branch} cannot be read"; return; }
  # The task's custody refs, each with whether it is landed: read for --json,
  # and as the tips when none is named.
  if [ "$json" = 1 ] || [ "$#" -eq 0 ]; then
    custody_rows=$(fm_custody_list "$checkout" "$FM_CUSTODY_NS/$task") || {
      fm_custody_unknown "$json" "the custody refs cannot be listed"
      return
    }
  fi
  while IFS=$'\t' read -r name sha; do
    [ -n "$name" ] || continue
    rc=0
    fm_custody_landed "$checkout" "$sha" || rc=$?
    case "$rc" in 0) state=true ;; 1) state=false ;; *) state=null ;; esac
    custody_json+="$sep{\"ref\":$(fm_custody_json_string "$name"),\"sha\":\"$sha\",\"landed\":$state}"
    sep=,
  done <<< "$custody_rows"
  if [ "$#" -eq 0 ]; then
    while IFS=$'\t' read -r name sha; do
      [ -z "$name" ] || set -- "$@" "$sha"
    done <<< "$custody_rows"
  fi
  sep=
  for arg in "$@"; do
    sha=$(git -C "$checkout" rev-parse --verify --quiet "$arg^{commit}" 2>/dev/null) || {
      fm_custody_scratch_drop
      fm_custody_unknown "$json" "$arg does not resolve to a commit"
      return
    }
    rc=0
    fm_custody_landed "$checkout" "$sha" || rc=$?
    holder=
    if [ "$rc" = 0 ]; then
      state=landed
    else
      if [ "$json" != 1 ] || [ -n "$custody_rows" ]; then
        holder=$(fm_custody_holder "$checkout" "$task" "$sha") || {
          fm_custody_scratch_drop
          fm_custody_unknown "$json" "the custody refs of $task cannot be read"
          return
        }
      fi
      if [ -n "$holder" ]; then
        state=held
      elif [ "$rc" = 2 ]; then
        state=unknown
        why="$arg could not be compared with $FM_TASK_COPY_DEFAULT_REF: $FM_TASK_COPY_UNASKED"
      else
        state=unproven
        unproven+=" $sha"
      fi
    fi
    case "$state" in
      held) [ "$verdict" != landed ] || verdict=held ;;
      unproven) [ "$verdict" = unknown ] || verdict=unproven ;;
      unknown) verdict=unknown ;;
    esac
    tips_json+="$sep{\"ref\":$(fm_custody_json_string "$arg"),\"sha\":\"$sha\",\"state\":\"$state\""
    [ -z "$holder" ] || tips_json+=",\"custody\":$(fm_custody_json_string "$holder")"
    tips_json+="}"
    sep=,
  done
  fm_custody_scratch_drop
  [ "$verdict" != unproven ] || why="not landed and not in custody:$unproven"
  if [ "$json" = 1 ]; then
    printf '{"verdict":"%s","why":%s,"base":%s,"base_commit":"%s","tips":[%s],"custody":[%s]}\n' "$verdict" \
      "$(fm_custody_json_string "$why")" "$(fm_custody_json_string "$FM_TASK_COPY_DEFAULT_REF")" "$FM_TASK_COPY_DEFAULT_COMMIT" "$tips_json" "$custody_json"
  else
    case "$verdict" in
      unproven) printf 'unproven%s\n' "$unproven" ;;
      unknown) printf 'unknown %s\n' "$why" ;;
      *) printf '%s\n' "$verdict" ;;
    esac
  fi
  case "$verdict" in landed|held) return 0 ;; unproven) return 1 ;; *) return 2 ;; esac
}

fm_custody_hold() {  # <checkout> <task> <ref>...
  local checkout=$1 task=$2 arg sha
  [ "$#" -ge 3 ] || return 64
  shift 2
  fm_custody_task_valid "$task" || { echo "error: task id $task is not a valid custody name" >&2; return 1; }
  fm_custody_migrate "$checkout" || { echo "error: the earlier anchor and archive refs in $checkout could not be moved into custody" >&2; return 1; }
  for arg in "$@"; do
    sha=$(git -C "$checkout" rev-parse --verify --quiet "$arg^{commit}" 2>/dev/null) || {
      echo "error: $arg does not resolve to a commit in $checkout" >&2
      return 1
    }
    fm_custody_write "$checkout" "$task" "$sha" || {
      echo "error: $FM_CUSTODY_REF could not be written and verified at $sha" >&2
      return 1
    }
    printf 'held %s\n' "$FM_CUSTODY_REF"
  done
}

# A captain's drop authorizes release while the task's row, read through the
# configured backlog backend, is done or gone (archived); a reopened or started
# task is queued or in flight, and its refs are new work.
fm_custody_drop_active() {  # <data> <task>
  fm_backlog_drop_words_file_valid "$1/$2/captain-drop.md" || return 1
  fm_backlog_row_probe "$1" "$2" >/dev/null 2>&1 || true
  case "$FM_BACKLOG_ROW_RESULT" in
    not_found) return 0 ;;
    found)
      [ "${FM_BACKLOG_ROW_STATE%% *}" = "done" ] || return 1
      fm_backlog_row_show "$1" "$2" --full 2>/dev/null | python3 -I -c '
import json, sys
for line in sys.stdin:
    if line.startswith("  body: "):
        body = line[8:].rstrip("\n")
        if body.startswith(chr(34)):
            body = json.loads(body)
        marks = ("dropped", "Deliverable of the finished work: dropped")
        sys.exit(0 if any(part.strip() in marks for part in body.split("\n")) else 1)
sys.exit(1)' 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

fm_custody_release() {  # [--dropped] [--base <ref>] <checkout> <task>
  local dropped=0 base_ref='' state data home rc control meta
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dropped) dropped=1; shift ;;
      --base) [ "$#" -ge 2 ] || return 64; base_ref=$2; shift 2 ;;
      *) break ;;
    esac
  done
  [ "$#" -eq 2 ] || return 64
  [ "$dropped" = 1 ] || { fm_custody_release_run 0 "$base_ref" "$1" "$2"; return; }
  fm_custody_task_valid "$2" || { echo "error: task id $2 is not a valid custody name" >&2; return 1; }
  home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$FM_CUSTODY_DIR/.." && pwd)}}
  data=${FM_DATA_OVERRIDE:-$home/data}
  state=${FM_STATE_OVERRIDE:-$home/state}
  declare -F fm_lock_acquire_wait >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-wake-lib.sh
    . "$FM_CUSTODY_DIR/fm-wake-lib.sh"
  }
  declare -F fm_backlog_row_probe >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$FM_CUSTODY_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$FM_CUSTODY_DIR/fm-backlog-transition-lib.sh"
  }
  control="$state/.control-$2.lock"
  meta=$(fm_meta_lock_path "$state/$2.meta") || { echo "error: cannot resolve the task record lock for $2" >&2; return 1; }
  fm_lock_acquire_wait "$control" || return 1
  fm_lock_acquire_wait "$meta" || { fm_lock_release "$control" || true; return 1; }
  rc=0
  fm_custody_release_run 1 "$base_ref" "$1" "$2" "$data" || rc=$?
  fm_lock_release "$meta" || true
  fm_lock_release "$control" || true
  return "$rc"
}

fm_custody_release_run() {  # <dropped: 0|1> <base-ref> <checkout> <task> [<data>]
  local dropped=$1 base_ref=$2 checkout=$3 task=$4 data=${5:-} name sha rc=0 failed=0 rows
  fm_custody_task_valid "$task" || { echo "error: task id $task is not a valid custody name" >&2; return 1; }
  fm_custody_migrate "$checkout" || { echo "error: the earlier anchor and archive refs in $checkout could not be moved into custody" >&2; return 1; }
  if [ "$dropped" = 1 ]; then
    fm_custody_drop_active "$data" "$task" || {
      echo "error: $task has no active captain's drop (retained words at $data/$task/captain-drop.md and a done or archived backlog row); nothing was released" >&2
      return 1
    }
  else
    fm_custody_base "$checkout" "$base_ref" || { echo "error: the base ${base_ref:-default branch} cannot be read in $checkout" >&2; return 2; }
    fm_custody_store "$checkout" || return 2
  fi
  rows=$(fm_custody_list "$checkout" "$FM_CUSTODY_NS/$task") || {
    echo "error: the custody refs of $task cannot be listed in $checkout; nothing was released" >&2
    fm_custody_scratch_drop
    return 2
  }
  while IFS=$'\t' read -r name sha; do
    [ -n "$name" ] || continue
    if [ "$dropped" = 0 ]; then
      rc=0
      fm_custody_landed "$checkout" "$sha" || rc=$?
      [ "$rc" = 0 ] || { printf 'kept %s\n' "$name"; continue; }
    fi
    if git -C "$checkout" update-ref --no-deref -d "$name" "$sha"; then
      printf 'released %s\n' "$name"
    else
      failed=1
    fi
  done <<<"$rows"
  fm_custody_scratch_drop
  return "$failed"
}

if ! declare -F fm_task_copy_resolve_default >/dev/null 2>&1; then
  # shellcheck source=bin/fm-task-copy-lib.sh
  . "$FM_CUSTODY_DIR/fm-task-copy-lib.sh"
fi

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  case "${1:-}" in
    prove|hold|release)
      command=$1
      shift
      rc=0
      "fm_custody_$command" "$@" || rc=$?
      [ "$rc" != 64 ] || sed -n '6,8p' "$0" | sed 's/^# *//' >&2
      exit "$rc"
      ;;
    -h|--help) sed -n '2,/^# Exit 64/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) sed -n '6,8p' "$0" | sed 's/^# *//' >&2; exit 64 ;;
  esac
fi
