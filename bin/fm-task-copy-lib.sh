#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_TASK_COPY_* are output globals for sourcing callers.
# Which local copy a task record may name.
#
# A task record's worktree= names the local copy its work lives in. Four
# callers must agree on what may be named there, so the rules live here once:
#   - bin/fm-spawn.sh admits only an isolated worktree of the project as a new
#     task's copy (fm_task_copy_isolated);
#   - bin/fm-teardown.sh refuses to return a pool slot that another task record
#     still names (fm_task_copy_other_record);
#   - bin/fm-spawn.sh and bin/fm-home-seed.sh refuse a Treehouse allocation
#     while a pool slot that Treehouse's state does not durably hold contains a
#     task record's current copy (fm_task_copy_pool_slots_hold_no_current_copy);
#   - bin/fm-control.sh reassociate re-points a record at a replacement copy only
#     when both hold for that copy and it shares the project's repository
#     (fm_task_copy_same_repository).
# A record's prior_worktree= lines name copies the task worked in before a
# reassociation that stay its preserved custody, so the record scan counts them
# exactly like worktree= and home=. A pool slot the task left entirely is
# released to the pool instead (its HEAD is held in custody), so it is never one.
#
# Requires bin/fm-backend.sh (fm_meta_get), bin/fm-secondmate-parent-lib.sh
# (fm_firstmate_root_home), and bin/fm-wake-lib.sh to be sourced first;
# sources bin/fm-secondmate-registry-lib.sh and bin/fm-custody.sh itself when
# the caller has not.

FM_TASK_COPY_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
if ! declare -F secondmate_registry_parse_line >/dev/null 2>&1; then
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$FM_TASK_COPY_LIB_DIR/fm-secondmate-registry-lib.sh"
fi

# Interpret one completed ps observation without executing a process probe.
# Exit 1 proves absence only with empty stdout and either empty stderr or exactly
# macOS's not-found line for this PID; any other diagnostic makes that failed read
# unknown, and so does any other exit, a refused ps (126) included.
fm_task_copy_ps_observation_state() {  # <pid> <status> <stdout> <stderr>
  local pid=$1 rc=$2 observed=$3 diagnostic=$4
  case "$rc" in
    0)
      observed=${observed//[[:space:]]/}
      [ "$observed" = "$pid" ] || return 2
      return 0
      ;;
    1)
      [ -z "$observed" ] || return 2
      [ -z "$diagnostic" ] || [ "$diagnostic" = "ps: process id too large: $pid"$'\n' ] || return 2
      return 1
      ;;
    *) return 2 ;;
  esac
}

# Process observations are tri-state: 0 live, 1 absent, 2 unreadable. Only a
# completed ps read proves absence: a ps that was refused (126) or failed is
# unknown (2). No table read made under the restriction that refused ps stands in
# for it, because such a read can see only part of the table. No age or ancestry
# exception releases a lock naming a live PID, including a recycled PID.
fm_task_copy_launcher_state() {  # <pid>
  local pid=$1 observed diagnostic diagnostic_file rc=0
  diagnostic_file=$(mktemp "${TMPDIR:-/tmp}/fm-copy-ps.XXXXXX") || return 2
  observed=$(ps -p "$pid" -o pid= 2>"$diagnostic_file") || rc=$?
  # Retain even a whitespace-only diagnostic; failed reads are not absence.
  diagnostic=$(cat "$diagnostic_file" && printf '.') || {
    rm -f -- "$diagnostic_file"
    return 2
  }
  diagnostic=${diagnostic%.}
  rm -f -- "$diagnostic_file"
  fm_task_copy_ps_observation_state "$pid" "$rc" "$observed" "$diagnostic"
}

# The physical path of an existing directory, or a failure.
fm_task_copy_canonical_dir() {  # <path>
  local target=$1
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  ( cd "$target" && pwd -P )
}

# The same canonical path assigned to <out-var> without a fork: a command substitution
# forks a subshell, Bash 3.2 does not act on SIGTERM while it reads one's pipe, and a
# fork that never finishes (the stall of data/fm-teardown-pure-bash-spin/report.md) then holds
# its parent past the signal. The working directory and OLDPWD are put back; a caller's
# own directory that is gone is replaced by /.
fm_task_copy_canonical_dir_to() {  # <out-var> <path>
  local _fm_cd_out=$1 _fm_cd_target=$2 _fm_cd_saved=$PWD _fm_cd_old=${OLDPWD-} _fm_cd_real
  printf -v "$_fm_cd_out" '%s' ''
  [ -n "$_fm_cd_target" ] || return 1
  [ -d "$_fm_cd_target" ] || return 1
  if ! cd -P -- "$_fm_cd_target"; then
    return 1
  fi
  _fm_cd_real=$PWD
  cd -- "$_fm_cd_saved" 2>/dev/null || cd / || true
  OLDPWD=$_fm_cd_old
  printf -v "$_fm_cd_out" '%s' "$_fm_cd_real"
}

fm_task_copy_paths_overlap() {  # <canonical-a> <canonical-b>
  local a=$1 b=$2
  [ -n "$a" ] && [ -n "$b" ] || return 1
  [ "$a" = "$b" ] && return 0
  case "$a" in "$b"/*) return 0 ;; esac
  case "$b" in "$a"/*) return 0 ;; esac
  [ "$a" = / ] || [ "$b" = / ]
}

fm_task_copy_default_branch() {
  local project=$1 ref branch
  ref=$(git -C "$project" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    printf '%s\n' "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$project" show-ref --verify --quiet "refs/heads/$branch"; then
      printf '%s\n' "$branch"
      return 0
    fi
  done
  return 1
}

# The branch origin's HEAD names, asked of origin now: the local origin/HEAD is
# not moved by a fetch. <runner>..., when given, bounds the call.
fm_task_copy_origin_default() {  # <worktree> [<runner>...]
  local worktree=$1 listing first
  shift
  listing=$("$@" git -C "$worktree" ls-remote --symref origin HEAD </dev/null 2>/dev/null) || return 1
  first=${listing%%$'\n'*}
  case "$first" in "ref: refs/heads/"*$'\t'HEAD) ;; *) return 1 ;; esac
  first=${first#ref: refs/heads/}
  printf '%s\n' "${first%$'\t'HEAD}"
}

# A failed content check is no verdict on the work while FM_TASK_COPY_UNASKED
# names why: it is cleared only once the check compared the two trees, and a
# merge conflict is that comparison's answer. With no-fetch the same rule reads
# the refs already here: merge-tree adds objects only, and no ref or worktree moves.
FM_TASK_COPY_UNASKED=
FM_TASK_COPY_DEFAULT_REF=
FM_TASK_COPY_DEFAULT_COMMIT=
FM_TASK_COPY_DEFAULT_TREE=
FM_TASK_COPY_MERGE_DRIVERS=

# Resolves the default branch the content check compares with: origin's
# remote-tracking branch when <worktree> has an origin, fetched first unless
# no-fetch, and otherwise the local branch. Without <default-branch>, a fetching
# call asks origin which branch is its default. Sets FM_TASK_COPY_DEFAULT_REF, its
# commit FM_TASK_COPY_DEFAULT_COMMIT, its tree FM_TASK_COPY_DEFAULT_TREE and the
# repository's configured merge driver keys FM_TASK_COPY_MERGE_DRIVERS, so a
# caller comparing many heads of one repository resolves them once.
fm_task_copy_resolve_default() {  # <worktree> <project> [<default-branch>] [no-fetch]
  local worktree=$1 project=$2 name=${3:-} fetch=${4:-} ref resolved origin=0
  FM_TASK_COPY_UNASKED='the content check could not compare with the default branch'
  FM_TASK_COPY_DEFAULT_REF=
  FM_TASK_COPY_DEFAULT_COMMIT=
  FM_TASK_COPY_DEFAULT_TREE=
  FM_TASK_COPY_MERGE_DRIVERS=
  [ -d "$worktree" ] || return 1
  ! git -C "$worktree" remote get-url origin >/dev/null 2>&1 || origin=1
  if [ -z "$name" ] && [ "$origin" = 1 ] && [ "$fetch" != no-fetch ]; then
    name=$(fm_task_copy_origin_default "$worktree") || {
      FM_TASK_COPY_UNASKED="origin's default branch could not be read"
      return 1
    }
  fi
  [ -n "$name" ] || name=$(fm_task_copy_default_branch "$project") || return 1
  if [ "$origin" = 1 ]; then
    [ "$fetch" = no-fetch ] || git -C "$worktree" fetch --quiet origin "+refs/heads/$name:refs/remotes/origin/$name" >/dev/null 2>&1 || {
      FM_TASK_COPY_UNASKED="origin/$name could not be fetched"
      return 1
    }
    ref="refs/remotes/origin/$name"
  elif git -C "$worktree" rev-parse --quiet --verify "refs/heads/$name" >/dev/null 2>&1; then
    ref="refs/heads/$name"
  else
    return 1
  fi
  resolved=$(git -C "$worktree" rev-parse "$ref^{commit}" "$ref^{tree}" 2>/dev/null) || return 1
  FM_TASK_COPY_DEFAULT_COMMIT=${resolved%%$'\n'*}
  FM_TASK_COPY_DEFAULT_TREE=${resolved#*$'\n'}
  [ -n "$FM_TASK_COPY_DEFAULT_COMMIT" ] && [ -n "$FM_TASK_COPY_DEFAULT_TREE" ] \
    && [ "$FM_TASK_COPY_DEFAULT_TREE" != "$resolved" ] || return 1
  FM_TASK_COPY_MERGE_DRIVERS=$(git -C "$worktree" config --name-only --get-regexp '^merge\..*\.driver$' 2>/dev/null) \
    || [ "$?" = 1 ] || return 1
  FM_TASK_COPY_DEFAULT_REF=$ref
}

# True when the default branch that fm_task_copy_resolve_default resolved already
# carries <head-ref>'s content: merging <head-ref> into it leaves its tree as it is.
# A merge driver may keep the default's side and drop <head-ref>'s, so every
# configured one, and the built-in union, is made to conflict.
fm_task_copy_content_in_resolved() {  # <worktree> <head-ref>
  local merged key opts=(-c merge.renormalize=false -c merge.union.driver=false)
  FM_TASK_COPY_UNASKED='the content check could not compare with the default branch'
  [ -n "$FM_TASK_COPY_DEFAULT_COMMIT" ] && [ -n "$FM_TASK_COPY_DEFAULT_TREE" ] || return 1
  while IFS= read -r key; do
    case "$key" in
      '') ;;
      *=*) return 1 ;;
      *) opts+=(-c "$key=false") ;;
    esac
  done <<< "$FM_TASK_COPY_MERGE_DRIVERS"
  merged=$(git -C "$1" "${opts[@]}" merge-tree --write-tree "$FM_TASK_COPY_DEFAULT_COMMIT" "$2" 2>/dev/null) || {
    [ "$?" != 1 ] || FM_TASK_COPY_UNASKED=
    return 1
  }
  FM_TASK_COPY_UNASKED=
  [ "${merged%%$'\n'*}" = "$FM_TASK_COPY_DEFAULT_TREE" ]
}

fm_task_copy_content_in_default() {  # <worktree> <project> [<default-branch>] [<head-ref>] [no-fetch]
  fm_task_copy_resolve_default "$1" "$2" "${3:-}" "${5:-}" && fm_task_copy_content_in_resolved "$1" "${4:-HEAD}"
}

# The porcelain status lines of <copy> that are its own uncommitted work:
# Firstmate's hook files do not count, and neither does the untracked entry of
# each of the task's own <nested-copy> paths inside <copy>, since each of those
# is preserved or proved on its own.
fm_task_copy_dirty_status() {  # <porcelain-status> [<copy> <nested-copy>...]
  local status=$1 copy=${2:-} line nested
  shift
  [ "$#" -eq 0 ] || shift
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'?? .claude/'*|'?? .fm-grok-turnend'|'?? .fm-kimi-turnend') continue ;;
    esac
    for nested in "$@"; do
      case "$nested" in
        "$copy"/*) [ "$line" != "?? ${nested#"$copy"/}/" ] || continue 2 ;;
      esac
    done
    printf '%s\n' "$line"
  done <<< "$status"
}

# The canonical paths of the task's own prior_worktree= copies that lie strictly
# inside <slot>: the copies a reset or release of that slot would sweep away.
# Shared by bin/fm-control.sh reassociate and bin/fm-teardown.sh.
fm_task_copy_priors_inside() {  # <meta> <slot>
  local meta=$1 slot=$2 line prior_real
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in prior_worktree=?*) ;; *) continue ;; esac
    prior_real=$(fm_task_copy_canonical_dir "${line#prior_worktree=}") || continue
    case "$prior_real" in "$slot"/*) printf '%s\n' "$prior_real" ;; esac
  done < "$meta"
}

# The one rule for a task's own copy that a pool slot reset or release may
# sweep away, shared by bin/fm-control.sh reassociate and bin/fm-teardown.sh:
# <copy> must be a clean Git worktree root (fm_task_copy_dirty_status, with the
# task's own <nested-copy> paths) whose HEAD the task's custody in <project>
# holds (bin/fm-custody.sh). With <write> 1 a HEAD not yet held is held and
# verified; with 0 nothing is written and an unheld HEAD returns 2.
# FM_TASK_COPY_HEAD names the HEAD and FM_TASK_COPY_CUSTODY the custody ref that
# holds it. Any other failure returns 1 with FM_TASK_COPY_REASON, a clause
# following the copy's path, and FM_TASK_COPY_DIRTY listing any dirt. A failure
# that stays the same until someone decides (not a worktree root, unresolved
# HEAD) also sets FM_TASK_COPY_STABLE to its predicate id; a Git read or write
# failure leaves it empty.
FM_TASK_COPY_HEAD=
FM_TASK_COPY_CUSTODY=
FM_TASK_COPY_DIRTY=
FM_TASK_COPY_STABLE=
fm_task_copy_preserve() {  # <project> <task> <copy> <write> [<nested-copy>...]
  local project=$1 task=$2 copy=$3 write=$4 top status
  shift 4
  FM_TASK_COPY_HEAD=
  FM_TASK_COPY_CUSTODY=
  FM_TASK_COPY_DIRTY=
  FM_TASK_COPY_STABLE=
  FM_TASK_COPY_REASON=
  top=$(git -C "$copy" rev-parse --show-toplevel 2>/dev/null) \
    && top=$(fm_task_copy_canonical_dir "$top") && [ "$top" = "$copy" ] || {
    FM_TASK_COPY_STABLE='copy-worktree-root'
    FM_TASK_COPY_REASON="is not a Git worktree root, so its contents cannot be proved preserved"
    return 1
  }
  status=$(git -C "$copy" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || {
    FM_TASK_COPY_REASON="cannot be inspected for uncommitted changes"
    return 1
  }
  FM_TASK_COPY_DIRTY=$(fm_task_copy_dirty_status "$status" "$copy" "$@")
  if [ -n "$FM_TASK_COPY_DIRTY" ]; then
    FM_TASK_COPY_REASON="has uncommitted or untracked-unignored changes"
    return 1
  fi
  FM_TASK_COPY_HEAD=$(git -C "$copy" rev-parse --verify --quiet 'HEAD^{commit}') || {
    FM_TASK_COPY_STABLE='copy-head-resolved'
    FM_TASK_COPY_REASON="has a HEAD that cannot be resolved"
    return 1
  }
  fm_custody_migrate "$project" || {
    FM_TASK_COPY_REASON="cannot be proved held: the earlier anchor and archive refs could not be moved into custody"
    return 1
  }
  FM_TASK_COPY_CUSTODY=$(fm_custody_holder "$project" "$task" "$FM_TASK_COPY_HEAD") || {
    FM_TASK_COPY_REASON="cannot be proved held: the custody refs of $task could not be read"
    return 1
  }
  [ -z "$FM_TASK_COPY_CUSTODY" ] || return 0
  [ "$write" = 1 ] || return 2
  fm_custody_write "$project" "$task" "$FM_TASK_COPY_HEAD" || {
    FM_TASK_COPY_REASON="could not be held: $FM_CUSTODY_REF could not be written and verified at $FM_TASK_COPY_HEAD"
    return 1
  }
  FM_TASK_COPY_CUSTODY=$FM_CUSTODY_REF
}

# True when <path> is an isolated worktree of <project>: a real directory that
# is its own worktree root, is not the project checkout itself, and is not the
# repository's primary checkout. FM_TASK_COPY_TOP is left holding the worktree
# root the check read, and FM_TASK_COPY_REASON a short phrase naming why a
# rejected path failed, both for refusal messages.
FM_TASK_COPY_TOP=
FM_TASK_COPY_REASON=
FM_TASK_COPY_PROVIDER=
fm_task_copy_provider() {
  local raw=${FM_WORKSPACE_PROVIDER:-}
  FM_TASK_COPY_PROVIDER=
  case "$raw" in
    ''|treehouse) FM_TASK_COPY_PROVIDER=treehouse ;;
    custody-cow) FM_TASK_COPY_PROVIDER=custody-cow ;;
    *)
      FM_TASK_COPY_REASON="unsupported FM_WORKSPACE_PROVIDER '$raw' (expected treehouse or custody-cow); workspace isolation refused"
      return 1
      ;;
  esac
}

fm_task_copy_verify_filesystem() {  # <path>
  local target=$1 helper="$FM_TASK_COPY_LIB_DIR/fm_workspace_custody.py" out
  if [ ! -f "$helper" ] || [ -L "$helper" ]; then
    FM_TASK_COPY_REASON="workspace custody helper '$helper' is missing or symlinked; filesystem verification refused"
    return 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    FM_TASK_COPY_REASON="python3 is unavailable; workspace custody verification refused"
    return 1
  fi
  if ! out=$(python3 "$helper" --verify-mount "$target" 2>&1); then
    FM_TASK_COPY_REASON=${out:-"filesystem verification failed for '$target'; workspace custody refused"}
    return 1
  fi
}

fm_task_copy_isolated() {  # <path> <project>
  local path=$1 project=$2 wt_real wt_top_real wt_git_dir proj_real proj_common
  FM_TASK_COPY_TOP=
  FM_TASK_COPY_REASON=
  fm_task_copy_provider || return 1
  wt_real=
  if ! wt_real=$(cd "$path" 2>/dev/null && pwd -P); then
    wt_real=
  fi
  if [ -z "$wt_real" ]; then
    FM_TASK_COPY_REASON="it is not a readable directory"
    return 1
  fi
  FM_TASK_COPY_TOP=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  # A path in no repository leaves the toplevel empty, and that empty value must
  # never reach `cd`: bash before 5.3 accepts `cd ""` as a successful no-op, so
  # it would resolve to the caller's OWN cwd and report the path as a
  # subdirectory of whatever checkout firstmate happens to be running from.
  wt_top_real=
  if [ -n "$FM_TASK_COPY_TOP" ] && ! wt_top_real=$(cd "$FM_TASK_COPY_TOP" 2>/dev/null && pwd -P); then
    wt_top_real=
  fi
  if [ -z "$wt_top_real" ]; then
    FM_TASK_COPY_REASON="it is not inside a git worktree"
    return 1
  fi
  if [ "$wt_real" != "$wt_top_real" ]; then
    FM_TASK_COPY_REASON="it is a subdirectory of worktree root '$wt_top_real', not a worktree root"
    return 1
  fi
  # The project may be spelled through a symlink; compare physical forms, and
  # fall back to the spelling given when it does not resolve.
  if ! proj_real=$(cd "$project" 2>/dev/null && pwd -P); then
    proj_real=$project
  fi
  if [ "$wt_real" = "$proj_real" ]; then
    FM_TASK_COPY_REASON="it is the project checkout itself"
    return 1
  fi
  # The primary checkout uses the repository's common git dir as its own git
  # dir. A linked project home has a different top-level, but the same common
  # dir, so comparing only the two working directories cannot protect primary.
  wt_git_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) &&
    wt_git_dir=$(cd "$wt_git_dir" 2>/dev/null && pwd -P) || wt_git_dir=
  proj_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    proj_common=$(cd "$proj_common" 2>/dev/null && pwd -P) || proj_common=
  if [ -z "$wt_git_dir" ] || [ -z "$proj_common" ]; then
    FM_TASK_COPY_REASON="its git directory could not be resolved"
    return 1
  fi
  if [ "$wt_git_dir" = "$proj_common" ]; then
    FM_TASK_COPY_REASON="it is the repository's primary checkout (its git dir is the project's common git dir)"
    return 1
  fi
  [ "$FM_TASK_COPY_PROVIDER" != custody-cow ] || fm_task_copy_verify_filesystem "$wt_real" || return 1
  return 0
}

# Prints the canonical Git common directory of the checkout at <path>. It
# changes directory, so call it only in a command substitution.
fm_task_copy_common_dir() {  # <path>
  local common
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  cd "$common" 2>/dev/null && pwd -P
}

# True when <path> is a checkout of the same repository as <project>: both
# resolve to one Git common directory. An isolated worktree of some other
# repository passes fm_task_copy_isolated but fails this. A caller checking many
# paths against one project may pass the project's fm_task_copy_common_dir.
fm_task_copy_same_repository() {  # <path> <project> [<project-common-dir>]
  local path_common proj_common=${3:-}
  path_common=$(fm_task_copy_common_dir "$1") || return 1
  [ -n "$proj_common" ] || proj_common=$(fm_task_copy_common_dir "$2") || return 1
  [ "$path_common" = "$proj_common" ]
}

# Succeeds when every registration <canonical-clone> keeps can be read. Fails
# when one cannot, and sets FM_TASK_COPY_UNREADABLE_REGISTRATION to the path of
# the first part that cannot be read, byte-exact (assigned, never captured as
# text), so the one scan that finds it is the one that names it; it stays empty
# when the failure is not a registration (the clone's own Git directory cannot
# be read). git leaves out a registration it cannot read and still exits 0, so
# the list alone cannot tell a clone that registers nothing from one whose
# registrations are hidden: the registration folder must list, and each
# registration's folder (whatever its name, a leading dot or a newline in it
# included) must list and its gitdir file read. A registration, or a gitdir,
# that is a link whose target cannot be checked (dangling, or inside a folder
# nobody may search) is hidden the same way, so it counts as unreadable too. A
# registration folder with no gitdir file and no gitdir link is a broken one
# that git itself ignores, not an unreadable one.
FM_TASK_COPY_UNREADABLE_REGISTRATION=
fm_task_copy_registrations_readable() {  # <canonical-clone>
  local common store entry
  FM_TASK_COPY_UNREADABLE_REGISTRATION=
  # The trailing "." keeps a final newline of the path through the capture.
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null && printf .) || return 1
  common=${common%.}
  common=${common%$'\n'}
  store=$common/worktrees
  [ -e "$store" ] || [ -L "$store" ] || return 0
  [ -d "$store" ] && [ -r "$store" ] && [ -x "$store" ] || { FM_TASK_COPY_UNREADABLE_REGISTRATION=$store; return 1; }
  for entry in "$store"/* "$store"/.[!.]* "$store"/..?*; do
    if [ -L "$entry" ] && [ ! -e "$entry" ]; then FM_TASK_COPY_UNREADABLE_REGISTRATION=$entry; return 1; fi
    [ -d "$entry" ] || continue
    if [ ! -r "$entry" ] || [ ! -x "$entry" ]; then FM_TASK_COPY_UNREADABLE_REGISTRATION=$entry; return 1; fi
    if [ -L "$entry/gitdir" ] && [ ! -e "$entry/gitdir" ]; then FM_TASK_COPY_UNREADABLE_REGISTRATION=$entry/gitdir; return 1; fi
    [ -e "$entry/gitdir" ] || continue
    if [ ! -r "$entry/gitdir" ]; then FM_TASK_COPY_UNREADABLE_REGISTRATION=$entry/gitdir; return 1; fi
  done
  return 0
}

# Prints " (registration <path> cannot be read)" with <path> quoted the way
# printf %q quotes it, so every byte of it, a newline included, survives on one
# line, and nothing for an empty path. It reads nothing: the path is the one
# fm_task_copy_registrations_readable recorded.
fm_task_copy_unreadable_registration_note() {  # <recorded path>
  [ -n "$1" ] || return 0
  printf ' (registration %q cannot be read)' "$1"
}

# Prints the one text every report gives for a registration list that could not
# be read: "<subject> worktree registration list could not be read", then the
# note naming the registration fm_task_copy_registrations_readable recorded in
# FM_TASK_COPY_UNREADABLE_REGISTRATION, and nothing more when it recorded none.
# Every site that reports a failed fm_task_copy_read_registered_nested uses it,
# so none drops or misstates the recorded registration.
fm_task_copy_unreadable_list_text() {  # <subject>
  printf '%s worktree registration list could not be read%s' "$1" \
    "$(fm_task_copy_unreadable_registration_note "${FM_TASK_COPY_UNREADABLE_REGISTRATION:-}")"
}

# Sets FM_TASK_COPY_NESTED to the canonical path of every worktree
# <canonical-clone> has registered strictly inside itself, one per line, and
# succeeds. A registered copy whose directory is gone keeps its raw path. Fails
# when the registration list cannot be read, so a caller never takes an
# unreadable list for an empty one: then FM_TASK_COPY_NESTED is empty and
# FM_TASK_COPY_UNREADABLE_REGISTRATION names the registration only when the
# registration scan (fm_task_copy_registrations_readable) found it unreadable;
# a git listing that fails, after partial output or none, names none. It runs in
# the caller's shell (never inside a command substitution) so both stay set.
FM_TASK_COPY_NESTED=
fm_task_copy_read_registered_nested() {  # <canonical-clone>
  local clone=$1 field path canon list=''
  FM_TASK_COPY_NESTED=
  fm_task_copy_registrations_readable "$clone" || return 1
  while IFS= read -r -d '' field; do
    case "$field" in
      registration-list-unreadable) return 1 ;;
      'worktree '*) path=${field#worktree } ;;
      *) continue ;;
    esac
    canon=$(fm_task_copy_canonical_dir "$path") || canon=$path
    case "$canon" in "$clone"/*) list+=$canon$'\n' ;; esac
  done < <(git -C "$clone" worktree list --porcelain -z 2>/dev/null || printf '\0registration-list-unreadable\0')
  FM_TASK_COPY_NESTED=${list%$'\n'}
}

# The local copies a task record names, one "<field> <path>" entry each: the
# last worktree= and home= values (the values every reader of those fields
# uses) and every prior_worktree= line. Filled into FM_TASK_COPY_RECORD_PATHS by
# pure bash, with no process substitution and no command substitution: a
# per-record loop that read these through `< <(...)` kept one pipe fd open per
# record until its function returned, and Bash 3.2 faulted in its next fork once
# a pipe reached fd 256 (data/fm-teardown-pure-bash-spin/report.md). A caller
# that makes other calls while it walks the entries copies the array first,
# because a nested call refills it.
FM_TASK_COPY_RECORD_PATHS=()
fm_task_copy_record_paths_to() {  # <meta>
  local meta=$1 value line
  FM_TASK_COPY_RECORD_PATHS=()
  for value in worktree home; do
    fm_meta_get_to line "$meta" "$value"
    [ -z "$line" ] || FM_TASK_COPY_RECORD_PATHS+=("$value $line")
  done
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      prior_worktree=?*) FM_TASK_COPY_RECORD_PATHS+=("prior_worktree ${line#prior_worktree=}") ;;
    esac
  done < "$meta" 2>/dev/null || true
}

# The same entries, one "<field> <path>" line each, for a caller that wants text.
fm_task_copy_record_paths() {  # <meta>
  local entry
  fm_task_copy_record_paths_to "$1"
  for entry in ${FM_TASK_COPY_RECORD_PATHS[@]+"${FM_TASK_COPY_RECORD_PATHS[@]}"}; do
    printf '%s\n' "$entry"
  done
}

fm_task_copy_ancestor_current() {
  local meta=$1 state=$2 field=$3 copy=$4 target=$5 home owner parent id depth=0
  case "$field" in worktree|home) ;; *) return 1 ;; esac
  case "$target" in "$copy"/*) ;; *) return 1 ;; esac
  [ "$(fm_meta_get "$meta" kind)" = secondmate ] || return 1
  owner=$(fm_meta_get "$meta" home)
  [ -n "$owner" ] || owner=$(fm_meta_get "$meta" worktree)
  owner=$(fm_task_copy_canonical_dir "$owner") || return 1
  home=$(fm_task_copy_canonical_dir "$state") || return 1
  home=${home%/*}
  while [ "$depth" -lt 64 ]; do
    fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent" || return 1
    [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || return 1
    parent=$(fm_task_copy_canonical_dir "$FM_SECONDMATE_PARENT_HOME") || return 1
    if [ "$home" = "$owner" ]; then
      [ "${meta%/*}" -ef "$parent/state" ] || return 1
      id=${meta##*/}
      id=${id%.meta}
      secondmate_registry_validate_bindings "$parent/data/secondmates.md" \
        secondmate_registry_path_key "$id" "$home" || return 1
      [ "$SECONDMATE_REGISTRY_MATCH_REMOTE" = 0 ]
      return
    fi
    home=$parent
    depth=$((depth + 1))
  done
  return 1
}

# Whether a task record in this home or any locally registered Firstmate home
# names a canonical copy overlapping <path> in worktree=, home=, or
# prior_worktree=. The current record is excluded, and so is every optional
# <skip-meta> record: bin/fm-control.sh reassociate passes the records it
# re-points together in one call, and checks those against each other itself.
# Returns 0 on overlap, setting FM_TASK_COPY_OTHER_ID and
# FM_TASK_COPY_OTHER_FIELD;
# 1 for no overlap or a missing path; 2 when the scan cannot be completed; 3 when
# the walk ran past FM_TASK_COPY_SCAN_LIMIT_SECS (below).
#
# FM_TASK_COPY_SCAN_LIMIT_SECS: a caller that holds a lock other processes wait on
# sets it, for the one call, to the seconds the walk may run; 0 (the default) is
# unbounded. This library does not know whether any lock is held: the caller says
# so by setting the value. The walk reads only. It checks the clock before each
# task record (a pure-bash walk cannot be interrupted), and past the limit it
# stops with status 3 before reading that record, having changed nothing and
# signalled nothing. The caller decides what to refuse.
#
# Identity, not spelling: the same record reached through a differently
# resolved state dir (e.g. a symlinked $FM_HOME) is still <record-meta>. A
# differently named hardlink is another task's record, so the name must match
# too.
#
# A caller that sets FM_TASK_COPY_RELEASED_PRIOR_RETIRING to the retiring task's
# own record meta also passes over an overlap that is only another record's
# released root (fm_task_copy_prior_root_released); every other caller, and every
# other overlap, still counts.
FM_TASK_COPY_OTHER_ID=
FM_TASK_COPY_OTHER_FIELD=
FM_TASK_COPY_RELEASED_PRIOR_RETIRING=
FM_TASK_COPY_SCAN_LIMIT_SECS=0
fm_task_copy_other_record() {  # <record-meta> <record-state> <path> [<skip-meta>...]
  local record_meta=$1 record_state=$2 path=$3
  local target state_dir other_meta line field other_path other_real skip scan_end=0 released
  local -a rec_lines=()
  shift 3
  case "${FM_TASK_COPY_SCAN_LIMIT_SECS:-0}" in
    ''|*[!0-9]*) ;;
    *) [ "$((10#$FM_TASK_COPY_SCAN_LIMIT_SECS))" -le 0 ] || scan_end=$((SECONDS + 10#$FM_TASK_COPY_SCAN_LIMIT_SECS)) ;;
  esac
  FM_TASK_COPY_OTHER_ID=
  FM_TASK_COPY_OTHER_FIELD=
  target=$(fm_task_copy_canonical_dir "$path") || return 1
  fm_local_firstmate_state_dirs "$record_state" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 2
  }
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other_meta in "$state_dir"/*.meta; do
      [ -f "$other_meta" ] && [ ! -L "$other_meta" ] || continue
      [ "$scan_end" -le 0 ] || [ "$SECONDS" -lt "$scan_end" ] || return 3
      [ "${other_meta##*/}" = "${record_meta##*/}" ] && [ "$other_meta" -ef "$record_meta" ] && continue
      # An unreadable record cannot be read as "names no overlapping copy": the scan cannot be completed.
      [ -r "$other_meta" ] || {
        echo "REFUSED: task record $other_meta cannot be read, so no other holder of $path is proved absent; nothing was changed" >&2
        return 2
      }
      for skip in "$@"; do
        [ "${other_meta##*/}" = "${skip##*/}" ] && [ "$other_meta" -ef "$skip" ] && continue 2
      done
      fm_task_copy_record_paths_to "$other_meta"
      rec_lines=(${FM_TASK_COPY_RECORD_PATHS[@]+"${FM_TASK_COPY_RECORD_PATHS[@]}"})
      for line in ${rec_lines[@]+"${rec_lines[@]}"}; do
        field=${line%% *}
        other_path=${line#* }
        [ -n "$other_path" ] || continue
        other_real=$(fm_task_copy_canonical_dir "$other_path") || continue
        fm_task_copy_paths_overlap "$other_real" "$target" || continue
        fm_task_copy_ancestor_current "$other_meta" "$record_state" "$field" "$other_real" "$target" && continue
        if [ "$field" = prior_worktree ] && [ -n "$FM_TASK_COPY_RELEASED_PRIOR_RETIRING" ]; then
          released=0
          FM_TASK_COPY_SCAN_END=$scan_end
          fm_task_copy_prior_root_released "$other_meta" "$other_real" "$target" \
            "$FM_TASK_COPY_RELEASED_PRIOR_RETIRING" "${FM_LOCAL_FIRSTMATE_STATES[@]}" || released=$?
          FM_TASK_COPY_SCAN_END=0
          case "$released" in
            0) continue ;;
            3) return 3 ;;
          esac
        fi
        FM_TASK_COPY_OTHER_ID=$(basename "$other_meta" .meta)
        FM_TASK_COPY_OTHER_FIELD=$field
        return 0
      done
    done
  done
  return 1
}

# FM_TASK_COPY_SCAN_END: the SECONDS value a caller that holds a lock hands to the inner pass
# below, for the one call, so that its pass over every record ends where the caller's own walk
# must end; 0 (the default) is unbounded. Like the limit above it is a fact the caller states, set
# around the call and put back to 0 after it.
FM_TASK_COPY_SCAN_END=0
# Whether the prior_worktree= <root> of record <other-meta> is a pool slot root
# that task has left, so that it does not keep <target>, a copy of the retiring
# task strictly inside <root>, from being cleaned up. bin/fm-control.sh
# reassociate leaves two live records in this shape when it re-points them
# together off one slot root: each now works in its own copy nested in the root,
# and each names the root as prior_worktree=. All of these must hold, and any
# other shape keeps the overlap:
#   - <other-meta> is a ship or scout record, not an Orca task, and <root> is a
#     Treehouse pool slot of its project;
#   - its current copy (worktree=) lies strictly inside <root> and neither
#     contains, equals, nor lies inside <target>, so the record has been
#     re-pointed away from the root and its own copy is untouched;
#   - the retiring task is itself re-pointed off the root: <retiring-meta> names
#     <root> as a prior_worktree= of its own;
#   - no other record, apart from <other-meta> and the retiring task's
#     <retiring-meta>, still names <root> or a directory enclosing it as worktree=
#     or home=; a copy of some record inside <root> belongs to that record.
# <state-dir>... are the local Firstmate state directories to scan, as
# fm_local_firstmate_state_dirs produced them. <root> and <target> are canonical.
# Returns 0 when released, 1 when not (or when that cannot be told), and 3 when its pass
# over the records ran past FM_TASK_COPY_SCAN_END: it checks the clock before each record, reads
# only, and changes and signals nothing. A caller must read 3 as "stop", never as "not
# released", because every caller counts a failure as an overlap that keeps the copy.
fm_task_copy_prior_root_released() {  # <other-meta> <root> <target> <retiring-meta> <state-dir>...
  local other=$1 root=$2 target=$3 retiring=$4 kind project wt state_dir meta field path real line named scan_end=0
  shift 4
  case "${FM_TASK_COPY_SCAN_END:-0}" in
    ''|*[!0-9]*) ;;
    *) scan_end=$((10#$FM_TASK_COPY_SCAN_END)) ;;
  esac
  case "$target" in "$root"/*) ;; *) return 1 ;; esac
  kind=$(fm_meta_get "$other" kind)
  case "${kind:-ship}" in ship|scout) ;; *) return 1 ;; esac
  [ -z "$(fm_meta_get "$other" orca_worktree_id)" ] || return 1
  project=$(fm_meta_get "$other" project)
  [ -n "$project" ] && fm_treehouse_pool_slot "$project" "$root" || return 1
  wt=$(fm_task_copy_canonical_dir "$(fm_meta_get "$other" worktree)") || return 1
  case "$wt" in "$root"/*) ;; *) return 1 ;; esac
  ! fm_task_copy_paths_overlap "$wt" "$target" || return 1
  named=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in prior_worktree=?*) ;; *) continue ;; esac
    [ "$(fm_task_copy_canonical_dir "${line#prior_worktree=}" 2>/dev/null)" != "$root" ] || named=1
  done < "$retiring"
  [ "$named" = 1 ] || return 1
  for state_dir in "$@"; do
    for meta in "$state_dir"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      [ "$scan_end" -le 0 ] || [ "$SECONDS" -lt "$scan_end" ] || return 3
      [ "${meta##*/}" = "${other##*/}" ] && [ "$meta" -ef "$other" ] && continue
      [ "${meta##*/}" = "${retiring##*/}" ] && [ "$meta" -ef "$retiring" ] && continue
      for field in worktree home; do
        path=$(fm_meta_get "$meta" "$field")
        [ -n "$path" ] || continue
        real=$(fm_task_copy_canonical_dir "$path") || continue
        fm_task_copy_paths_overlap "$real" "$root" || continue
        case "$real" in "$root"/*) continue ;; esac
        return 1
      done
    done
  done
  return 0
}

# The pool slot of <project> that strictly contains <canonical-path>, or a
# failure when none does.
fm_task_copy_enclosing_pool_slot() {  # <project> <canonical-path>
  local project=$1 dir=${2%/*}
  while [ -n "$dir" ]; do
    if [ -f "${dir%/*/*}/treehouse-state.json" ] && fm_treehouse_pool_slot "$project" "$dir"; then
      printf '%s\n' "$dir"
      return 0
    fi
    dir=${dir%/*}
  done
  return 1
}

# The lease holder Treehouse writes on every entry it rebuilds from a corrupt
# or truncated state file. Treehouse never frees a recovered lease by itself
# (`treehouse return --all` skips it); it stays until it is returned by name or
# acknowledged with `treehouse lease --recover`. An ordinary lease is released
# only by treehouse return.
FM_TASK_COPY_TREEHOUSE_RECOVERED_HOLDER='recovered: state file was corrupt or truncated; verify before reuse'

# Whether Treehouse's own pool state durably holds pool slot <slot>, so that
# treehouse get cannot hand it out. treehouse get reuses only a slot its state
# file records as not leased (`treehouse get --help`: a leased worktree is never
# handed out by a later get until treehouse return releases it); a live owner
# process, dirt, or an unmerged HEAD also make a get skip a slot, but each of
# those can change before the get runs, so none of them counts here. Slot 124
# was handed out while it carried a recovered lease, so these callers still
# never prune, reset or return a held slot, and spawn checks every copy it is
# handed (the pass-over). Every
# entry naming <slot>'s directory, however its path is spelled, must be leased:
# an ordinary lease holds; a
# recovered lease (FM_TASK_COPY_TREEHOUSE_RECOVERED_HOLDER) holds only when
# <slot> is one of the given local Firstmate <home> directories, since a home
# freed and handed out is lost whole, nested copies or not. Reading the state
# needs jq; without it, with an unreadable state file, with no entry for
# <slot>, or with any relative or TSV-escaped entry path in the state, the slot
# is not proved held.
# Sets FM_TASK_COPY_SLOT_NAME to the slot's name in Treehouse state (the name
# treehouse status and treehouse lease use), or empty when no entry records
# <slot>; FM_TASK_COPY_SLOT_STATE to held, unleased, conflicting, recovered,
# escaped, relative, invalid (a matching row whose leased value is neither JSON true nor false nor absent), missing-jq, or unknown; FM_TASK_COPY_SLOT_HOLDER to the lease
# holder of the last leased entry that records <slot>, or empty; and on failure
# FM_TASK_COPY_SLOT_REASON to a clause following the slot's path.
# Returns 0 when held, 1 otherwise.
# The last state file read and its entries are kept in
# FM_TASK_COPY_POOL_STATE_FILE and FM_TASK_COPY_POOL_STATE_ENTRIES, so a scan
# reads each pool's state once; a scan clears both before it starts. A passed
# fm_task_copy_pool_state_strict leaves there the rows of the document it
# proved, so the next call for that file reads those rows and not the file.
FM_TASK_COPY_SLOT_NAME=
FM_TASK_COPY_SLOT_HOLDER=
FM_TASK_COPY_SLOT_STATE=
FM_TASK_COPY_SLOT_REASON=
# How many state rows are <slot>: rows that carry its name, or whose path is the same directory by identity (a differently
# spelled path, a symlink, whatever the row's name and holder). A caller that needs one consistent record requires 1, since
# FM_TASK_COPY_SLOT_HOLDER is only the last leased row's holder. Counted for every row, leased or not.
FM_TASK_COPY_SLOT_ROWS=0
FM_TASK_COPY_POOL_STATE_FILE=
FM_TASK_COPY_POOL_STATE_ENTRIES=
fm_task_copy_pool_slot_held() {  # <slot> [<home>...]
  local slot=$1 state leaf entries name leased holder path home matched=0 is_home=0
  local has_unleased=0 has_recovered=0 named=0
  shift
  state="${slot%/*/*}/treehouse-state.json"
  leaf=${slot#"${slot%/*/*}"}
  FM_TASK_COPY_SLOT_NAME=
  FM_TASK_COPY_SLOT_HOLDER=
  FM_TASK_COPY_SLOT_STATE=unknown
  FM_TASK_COPY_SLOT_REASON=
  FM_TASK_COPY_SLOT_ROWS=0
  if ! command -v jq >/dev/null 2>&1; then
    FM_TASK_COPY_SLOT_STATE=missing-jq
    FM_TASK_COPY_SLOT_REASON="cannot be proved leased: reading Treehouse state $state needs jq, which is not installed"
    return 1
  fi
  # One line per entry. Each field carries a one-letter prefix so none is ever
  # empty: tab is IFS whitespace, so read would otherwise merge an empty field
  # into its neighbour.
  if [ "$state" = "$FM_TASK_COPY_POOL_STATE_FILE" ]; then
    entries=$FM_TASK_COPY_POOL_STATE_ENTRIES
  else
    entries=$(jq -r '.worktrees[]? | [("L" + (if has("leased") == false or .leased == false then "unleased" elif .leased == true then "leased" else "invalid" end)), ("H" + (.lease_holder // "" | tostring)), ("N" + (.name // "" | tostring)), ("P" + (.path // "" | tostring))] | @tsv' "$state" 2>/dev/null) || {
      FM_TASK_COPY_SLOT_REASON="cannot be proved leased: Treehouse state $state cannot be read"
      return 1
    }
    FM_TASK_COPY_POOL_STATE_FILE=$state
    FM_TASK_COPY_POOL_STATE_ENTRIES=$entries
  fi
  for home in "$@"; do
    [ "$home" != "$slot" ] || is_home=1
  done
  while IFS=$'\t' read -r leased holder name path; do
    path=${path#P}
    [ -n "$path" ] || continue
    # @tsv escapes backslashes and line/field separators; relative paths
    # depend on the caller's working directory. Neither can prove identity.
    case "$path" in
      *\\*)
        FM_TASK_COPY_SLOT_STATE=escaped
        FM_TASK_COPY_SLOT_REASON="cannot be proved leased: Treehouse state $state contains an escaped entry path for entry '${name#N}': '$path' (TSV-escaped), which cannot be compared safely"
        return 1
        ;;
      /*) ;;
      *)
        FM_TASK_COPY_SLOT_STATE=relative
        FM_TASK_COPY_SLOT_REASON="cannot be proved leased: Treehouse state $state contains a relative entry path for entry '${name#N}': '$path'"
        return 1
        ;;
    esac
    if [ "$path" != "$slot" ]; then
      # Only ordinary leased entries may be skipped by their raw suffix:
      # skipping an unleased, invalid, or recovered-lease alias can hide a
      # conflict with a matching leased entry.
      case "$leased$holder" in
        Lunleased*|Linvalid*|"LleasedH$FM_TASK_COPY_TREEHOUSE_RECOVERED_HOLDER") ;;
        *) [ "${path#"${path%/*/*}"}" = "$leaf" ] || continue ;;
      esac
      # Bash's inode/device comparison resolves aliases without a subshell
      # and cd/pwd for every entry that reaches it in an unmatched scan.
      [ "$path" -ef "$slot" ] || continue
    fi
    matched=$((matched + 1))
    FM_TASK_COPY_SLOT_NAME=${name#N}
    # Only JSON true is leased and only JSON false (or no leased key, which is how Treehouse writes an unleased slot) is
    # unleased; any other value (a string, a number, null) cannot be read as either.
    if [ "${leased#L}" = invalid ]; then
      FM_TASK_COPY_SLOT_STATE=invalid
      FM_TASK_COPY_SLOT_REASON="cannot be proved leased or unleased: Treehouse state $state holds a leased value for entry '${name#N}' that is neither true nor false"
      return 1
    fi
    [ "${leased#L}" != leased ] || FM_TASK_COPY_SLOT_HOLDER=${holder#H}
    if [ "${leased#L}" != leased ]; then
      has_unleased=1
    elif [ "${holder#H}" = "$FM_TASK_COPY_TREEHOUSE_RECOVERED_HOLDER" ] && [ "$is_home" = 0 ]; then
      has_recovered=1
    fi
  done <<< "$entries"
  if [ "$matched" -gt 0 ]; then
    while IFS=$'\t' read -r _ _ name path; do
      path=${path#P}
      if [ "${name#N}" = "$FM_TASK_COPY_SLOT_NAME" ] || { [ -n "$path" ] && [ "$path" -ef "$slot" ]; }; then
        FM_TASK_COPY_SLOT_ROWS=$((FM_TASK_COPY_SLOT_ROWS + 1))
      fi
    done <<< "$entries"
  fi
  if [ "$has_unleased" = 1 ]; then
    if [ "$matched" = 1 ]; then
      # Ordinary leases safely skipped on the held path still affect the
      # remedy: any leased directory alias makes this a mixed slot, and a
      # duplicate name makes LeaseExisting select only its first record.
      while IFS=$'\t' read -r leased holder name path; do
        [ "${name#N}" != "$FM_TASK_COPY_SLOT_NAME" ] || named=$((named + 1))
        if [ "$leased" = Lleased ] && [ "${path#P}" -ef "$slot" ]; then
          matched=$((matched + 1))
          break
        fi
        [ "$named" -le 1 ] || break
      done <<< "$entries"
    fi
    if [ "$matched" -gt 1 ] || [ "$named" -gt 1 ]; then
      # LeaseExisting changes only the first entry with a given name: one
      # lease cannot reliably clear duplicate records in either entry order.
      FM_TASK_COPY_SLOT_STATE=conflicting
      FM_TASK_COPY_SLOT_REASON="has conflicting lease records in Treehouse state $state, including an unleased entry, so its hold cannot be proved"
    else
      FM_TASK_COPY_SLOT_STATE=unleased
      FM_TASK_COPY_SLOT_REASON="is not leased in Treehouse state $state, so treehouse get may hand it out"
    fi
    return 1
  fi
  if [ "$has_recovered" = 1 ]; then
    FM_TASK_COPY_SLOT_STATE=recovered
    FM_TASK_COPY_SLOT_REASON="is not a Firstmate home and carries Treehouse's recovered-state lease in $state, which Treehouse never frees by itself (treehouse return --all skips it): it stays until it is returned by name or acknowledged with treehouse lease --recover"
    return 1
  fi
  if [ "$matched" -gt 0 ]; then
    FM_TASK_COPY_SLOT_STATE=held
    return 0
  fi
  FM_TASK_COPY_SLOT_REASON="has no entry in Treehouse state $state, so its lease cannot be proved"
  return 1
}

# fm_task_copy_pool_state_strict <state-file>: the strict allow-list proof that the WHOLE Treehouse state file is one the
# installed Treehouse CLI reads as intact, read exactly as written: every number by its own text, every key once. A caller
# must have this proof before it reads any row of the file as a positive classification (bin/fm-spawn.sh
# spawn_classify_copy, before a copy is passed over OR claimed); a lenient read that coerces (a number read as text, a
# string read as a boolean, 1.0 read as 1, the last of two equal keys) is never a proof, because the real CLI calls such a
# file corrupt and rebuilds it. The row reader fm_task_copy_pool_slot_held stays lenient for its other callers. Returns 0
# only when ALL of these hold, in EVERY row, not only the row the caller wants:
#   - the file is a regular, readable, non-symlink file of UTF-8 text with no byte-order mark, holding exactly one JSON
#     document with no key repeated in any object and no NaN or Infinity;
#   - the document is an object whose `worktrees` is an array of objects, and whose `version`, when present, is an integer
#     literal from 0 to 4 (the versions the installed CLI reads; it refuses any other);
#   - each row has a string `name`, a non-empty string `path` and a `created_at` that is an RFC 3339 time;
#   - when present: `leased`, `destroying` and `seed_inventory_known` are booleans; `lease_id`, `lease_holder`,
#     `seed_inventory_digest`, `seed_auth_identity`, `seed_backend` and `base_branch` are strings; `leased_at` is an RFC
#     3339 time; `owner_pid` is an integer literal within 32 bits and `owner_started_at` one within 64 bits (no fraction and
#     no exponent: the CLI calls 1.0 and 1e3 corrupt there); `seeded_paths` is an array of strings; a JSON null is not
#     accepted for any of them (the CLI writes none);
#   - no key, in a row or at the top, has a non-ASCII letter or spells one of these names in another case (the CLI's decoder
#     matches names without regard to case);
#   - no string anywhere holds a \u escape of a lone UTF-16 surrogate. jq refuses a whole file with a lone HIGH surrogate
#     and reads a lone LOW one as U+FFFD; this proof refuses both, so for the low form it refuses a state that the jq reading
#     alone classified (as the spawn did at 1f2d57dc): a state entry that cannot be read as written is not classified.
# On success it puts the rows of the document it proved, in fm_task_copy_pool_slot_held's own form, in that reader's cache
# (FM_TASK_COPY_POOL_STATE_FILE and FM_TASK_COPY_POOL_STATE_ENTRIES), so the next fm_task_copy_pool_slot_held for a slot of
# this file classifies from the very bytes that were proved and reads no file; on failure it empties that cache. The file is
# read once, through a descriptor opened without following a symlink, so the bytes proved are the regular file's.
# These are the fields and forms the installed Treehouse (meeting the
# treehouse-lease floor in bin/fm-tools.tsv) decodes, found by feeding the real CLI each
# JSON type and literal form in each field (the table is recorded with the evidence of the task that added this function).
# Where the CLI is more lenient (a null, a non-ASCII key, a repeated key with equal types, year 0000) the proof refuses.
# A field that CLI does not decode is ignored, as the CLI ignores it. Sets FM_TASK_COPY_STRICT_REASON on failure. Needs
# python3.
FM_TASK_COPY_STRICT_REASON=
fm_task_copy_pool_state_strict() {  # <state-file>
  local state=$1 out
  FM_TASK_COPY_STRICT_REASON=
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  command -v python3 >/dev/null 2>&1 || { FM_TASK_COPY_STRICT_REASON="python3 is not installed"; return 1; }
  if out=$(python3 -I - "$state" <<'PY'
import datetime, json, os, re, stat, sys

path = sys.argv[1]

def not_intact(why):
    print(why)
    sys.exit(1)

try:
    if not stat.S_ISREG(os.lstat(path).st_mode):
        not_intact("is not a regular file (a symlink, a folder or a device)")
    # The bytes proved are read through this one descriptor, so a file swapped in after the check above is never what is read.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as fh:
        if not stat.S_ISREG(os.fstat(fh.fileno()).st_mode):
            not_intact("is not a regular file (a symlink, a folder or a device)")
        raw = fh.read()
except OSError as err:
    not_intact("cannot be read (%s)" % err.strerror)
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    not_intact("is not UTF-8 text")
if text.startswith("﻿"):
    not_intact("starts with a byte-order mark")

class Fraction:
    """A number written with a fraction or an exponent, kept as its text, so it is never an integer."""
    def __init__(self, text):
        self.text = text

def once(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise ValueError("the key %r appears twice in one object" % key)
        seen[key] = value
    return seen

def no_constant(name):
    raise ValueError("%s is not a JSON number" % name)

try:
    doc = json.loads(text, object_pairs_hook=once, parse_float=Fraction, parse_int=int, parse_constant=no_constant)
except ValueError as err:
    not_intact("is not one JSON document read exactly (%s)" % err)

# A \u escape of a lone surrogate decodes to a string that is not text; jq refuses the whole file for a high one and reads a
# low one as U+FFFD, and this proof refuses both.
todo = [doc]
while todo:
    item = todo.pop()
    if type(item) is dict:
        todo.extend(item.keys())
        todo.extend(item.values())
    elif type(item) is list:
        todo.extend(item)
    elif type(item) is str:
        try:
            item.encode("utf-8")
        except UnicodeEncodeError:
            not_intact("holds a \\u escape of a lone UTF-16 surrogate, which is not text")

TIME = re.compile(r"([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|[+-]([0-9]{2}):([0-9]{2}))")

def is_time(v):
    if type(v) is not str:
        return False
    m = TIME.fullmatch(v)
    if not m:
        return False
    try:
        datetime.datetime(*(int(g) for g in m.groups()[:6]))
    except ValueError:
        return False
    return m.group(8) == "Z" or (int(m.group(9)) <= 23 and int(m.group(10)) <= 59)

def is_str(v):
    return type(v) is str

def is_bool(v):
    return type(v) is bool

def int_within(bits):
    return lambda v: type(v) is int and -(1 << (bits - 1)) <= v < (1 << (bits - 1))

ROW = {
    "name": is_str, "path": lambda v: is_str(v) and v != "", "created_at": is_time,
    "leased": is_bool, "destroying": is_bool, "seed_inventory_known": is_bool,
    "lease_id": is_str, "lease_holder": is_str, "seed_inventory_digest": is_str, "seed_auth_identity": is_str,
    "seed_backend": is_str, "base_branch": is_str, "leased_at": is_time,
    "owner_pid": int_within(32), "owner_started_at": int_within(64),
    "seeded_paths": lambda v: type(v) is list and all(type(x) is str for x in v),
}
REQUIRED = ("name", "path", "created_at")
TOP = ("version", "worktrees")

def keys_exact(obj, known, where):
    for key in obj:
        if any(ord(c) > 127 for c in key):
            not_intact("%s has a key with a non-ASCII letter (%r)" % (where, key))
        if key.lower() in known and key != key.lower():
            not_intact("%s has the key %r, which the CLI reads as %r" % (where, key, key.lower()))

if type(doc) is not dict:
    not_intact("is not a JSON object")
keys_exact(doc, TOP, "the document")
if "version" in doc and not (type(doc["version"]) is int and 0 <= doc["version"] <= 4):
    not_intact("has a version that is not an integer from 0 to 4")
rows = doc.get("worktrees")
if type(rows) is not list:
    not_intact("has no worktrees array")
for n, row in enumerate(rows):
    if type(row) is not dict:
        not_intact("has row %d that is not an object" % n)
    keys_exact(row, ROW, "row %d" % n)
    for key in REQUIRED:
        if key not in row:
            not_intact("has row %d with no %s" % (n, key))
    for key, ok in ROW.items():
        if key in row and not ok(row[key]):
            not_intact("has row %d whose %s is not of the type or form the CLI reads" % (n, key))

# The rows of the proved document, exactly as fm_task_copy_pool_slot_held's jq reading writes them (one line per row, each
# field behind its one-letter prefix, escaped as jq's @tsv escapes: backslash, tab, line feed, carriage return).
def tsv(text):
    return text.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")

lines = []
for row in rows:
    lines.append("\t".join((
        "L" + ("leased" if row.get("leased") is True else "unleased"),
        "H" + tsv(row.get("lease_holder", "")),
        "N" + tsv(row["name"]),
        "P" + tsv(row["path"]),
    )))
sys.stdout.buffer.write("\n".join(lines).encode("utf-8"))
PY
  ); then
    FM_TASK_COPY_POOL_STATE_FILE=$state
    FM_TASK_COPY_POOL_STATE_ENTRIES=$out
    return 0
  fi
  FM_TASK_COPY_STRICT_REASON="Treehouse state $state ${out:-cannot be checked}"
  return 1
}

fm_treehouse_bin() {
  printf '%s' "${FM_TREEHOUSE_BIN:-treehouse}"
}

fm_treehouse_available() {
  if [ -n "${FM_TREEHOUSE_BIN:-}" ]; then
    [ -x "$FM_TREEHOUSE_BIN" ]
  else
    command -v treehouse >/dev/null 2>&1
  fi
}

# The pool folder treehouse get would allocate from when run in <project>, as
# treehouse pool-dir reports it: one absolute directory line, read without a
# slot scan or the state lock. Firstmate never predicts where Treehouse puts a
# pool. Fails when the installed treehouse has no pool-dir, the command fails,
# or its output is not exactly one absolute path line naming a directory.
fm_task_copy_treehouse_pool_dir() {  # <project>
  local project=$1 out
  fm_treehouse_available || return 1
  out=$(cd "$project" 2>/dev/null && "$(fm_treehouse_bin)" pool-dir </dev/null 2>/dev/null) || return 1
  case "$out" in /*) ;; *) return 1 ;; esac
  case "$out" in *$'\n'*) return 1 ;; esac
  [ -d "$out" ] || return 1
  printf '%s\n' "$out"
}

# treehouse status --json run from <project>, read once per process and kept,
# with a failed read kept as an empty listing, for every later call: one
# teardown reuses it across all its descendants. Sets
# FM_TASK_COPY_CURRENT_POOL_JSON; returns 0 only when the listing was read.
FM_TASK_COPY_CURRENT_POOL_JSON=
FM_TASK_COPY_POOL_LISTING_PROJECTS=()
FM_TASK_COPY_POOL_LISTINGS=()
fm_task_copy_current_pool_listing() {  # <project>
  local project=$1 i json=
  for ((i = 0; i < ${#FM_TASK_COPY_POOL_LISTING_PROJECTS[@]}; i++)); do
    [ "${FM_TASK_COPY_POOL_LISTING_PROJECTS[$i]}" = "$project" ] || continue
    FM_TASK_COPY_CURRENT_POOL_JSON=${FM_TASK_COPY_POOL_LISTINGS[$i]}
    [ -n "$FM_TASK_COPY_CURRENT_POOL_JSON" ]
    return
  done
  if fm_treehouse_available && command -v jq >/dev/null 2>&1; then
    json=$(cd "$project" 2>/dev/null && "$(fm_treehouse_bin)" status --json </dev/null 2>/dev/null) \
      && jq -e 'type == "array"' <<<"$json" >/dev/null 2>&1 || json=
  fi
  FM_TASK_COPY_POOL_LISTING_PROJECTS+=("$project")
  FM_TASK_COPY_POOL_LISTINGS+=("$json")
  FM_TASK_COPY_CURRENT_POOL_JSON=$json
  [ -n "$json" ]
}

# Drops every kept listing, so the next fm_task_copy_current_pool_listing reads the pool again. A caller whose own leases
# or returns changed the pool since an earlier read (bin/fm-skipped-copy-lib.sh) never decides from the kept one.
fm_task_copy_forget_pool_listings() {
  FM_TASK_COPY_POOL_LISTING_PROJECTS=()
  FM_TASK_COPY_POOL_LISTINGS=()
  FM_TASK_COPY_CURRENT_POOL_JSON=
}

# Where pool slot <slot>, named <state-name> in its own pool folder's state, stands
# against the pool Treehouse resolves for <project> today. Repointing origin or
# moving the Treehouse root moves the project to a new, initially empty folder
# and leaves earlier copies in the old one, whose state file still records them.
# treehouse get allocates from the current pool only, and treehouse lease and
# treehouse return <name> resolve a slot NAME there, so a name taken from an
# older folder's state would act on a different copy that shares it. When
# treehouse pool-dir answers (fm_task_copy_treehouse_pool_dir), a slot is in the
# current pool only when its pool folder is that directory as a resolved path;
# otherwise only a path that the status listing
# (fm_task_copy_current_pool_listing) holds is.
FM_TASK_COPY_POOL_CURRENCY=
FM_TASK_COPY_CURRENT_SLOT_NAME=
fm_task_copy_slot_in_current_pool() {  # <project> <slot> <state-name>
  local project=$1 slot=$2 state_name=$3 current listing name path
  FM_TASK_COPY_POOL_CURRENCY=unknown
  FM_TASK_COPY_CURRENT_SLOT_NAME=
  if [ -n "$state_name" ] && current=$(fm_task_copy_treehouse_pool_dir "$project"); then
    if [ "${slot%/*/*}" -ef "$current" ]; then
      FM_TASK_COPY_POOL_CURRENCY=current
      FM_TASK_COPY_CURRENT_SLOT_NAME=$state_name
      return 0
    fi
    FM_TASK_COPY_POOL_CURRENCY=superseded
    return 1
  fi
  fm_task_copy_current_pool_listing "$project" || return 1
  listing=$(jq -r '.[] | ["N" + (.name // "" | tostring), "P" + (.path // "" | tostring)] | @tsv' \
    <<<"$FM_TASK_COPY_CURRENT_POOL_JSON" 2>/dev/null) || return 1
  FM_TASK_COPY_POOL_CURRENCY=superseded
  while IFS=$'\t' read -r name path; do
    path=${path#P}
    [ -n "$path" ] || continue
    if [ "$path" = "$slot" ] || [ "$path" -ef "$slot" ]; then
      FM_TASK_COPY_POOL_CURRENCY=current
      FM_TASK_COPY_CURRENT_SLOT_NAME=${name#N}
      return 0
    fi
  done <<< "$listing"
  return 1
}

# True when no pool slot of <project> that treehouse get could hand out strictly
# contains the current copy (worktree=) of a task record in this home or any
# locally registered Firstmate home. treehouse get resets and reassigns the slot
# it hands out, so a slot holding a live record's nested copy must not be
# allocatable; a slot Treehouse's state durably holds
# (fm_task_copy_pool_slot_held) is never handed out, whatever lies inside it,
# nor is an unleased slot in a superseded pool folder
# (fm_task_copy_slot_in_current_pool), which is judged again at each call, and a
# slot a task merely left is not a record's current copy, so none of them
# stops the allocation. Slot 124 was handed out while it carried a recovered
# lease, so these callers still never prune, reset or return a held slot, and
# spawn checks every copy it is handed (the pass-over). A uniquely recorded
# unleased slot names the treehouse lease command that holds it in place
# without touching it; teardown's
# treehouse return releases that lease with the slot. Conflicting records
# instead need inspection and repair: lease selects only the first matching
# name, so it cannot reliably clear that refusal. No other refusal names a
# lease as a remedy. A registered local home
# that cannot be read is named in one warning line and skipped: one broken home
# must not stop every allocation for a project.
fm_task_copy_pool_slots_hold_no_current_copy() {  # <project> <record-state>
  local project=$1 record_state=$2 state_dir meta copy slot skipped id home remedy
  local -a homes=()
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  fm_local_firstmate_state_dirs "$record_state" tolerant
  for skipped in ${FM_LOCAL_FIRSTMATE_SKIPPED[@]+"${FM_LOCAL_FIRSTMATE_SKIPPED[@]}"}; do
    echo "warning: $skipped; its task records were not checked for a current copy inside a Treehouse pool slot" >&2
  done
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    home=$(fm_task_copy_canonical_dir "${state_dir%/*}") && homes+=("$home")
  done
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for meta in "$state_dir"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      copy=$(fm_meta_get "$meta" worktree)
      copy=$(fm_task_copy_canonical_dir "$copy") || continue
      slot=$(fm_task_copy_enclosing_pool_slot "$project" "$copy") || continue
      fm_task_copy_pool_slot_held "$slot" ${homes[@]+"${homes[@]}"} || true
      id=$(basename "$meta" .meta)
      case "$FM_TASK_COPY_SLOT_STATE" in
        held) continue ;;
        unleased)
          if fm_task_copy_slot_in_current_pool "$project" "$slot" "$FM_TASK_COPY_SLOT_NAME"; then
            remedy="To hold that slot in place without touching its contents, run: (cd '$project' && treehouse lease '$FM_TASK_COPY_CURRENT_SLOT_NAME' --lease-holder '$id')"
          elif [ "$FM_TASK_COPY_POOL_CURRENCY" = superseded ]; then
            continue
          else
            remedy="To hold that slot in place without touching its contents, confirm that treehouse status run from $project lists slot $FM_TASK_COPY_SLOT_NAME at $slot, then run: (cd '$project' && treehouse lease '$FM_TASK_COPY_SLOT_NAME' --lease-holder '$id')"
          fi
          ;;
        conflicting)
          remedy="Inspect the pool with: (cd '$project' && treehouse status); report the conflicting entries for repair before retrying. A lease cannot reliably clear this conflict."
          ;;
        recovered)
          remedy="treehouse lease refuses a slot that is already leased; inspect it with: (cd '$project' && treehouse status)"
          ;;
        escaped|relative)
          remedy="Have the pool owner remove or rename the offending entry so its recorded path is absolute and contains no TSV-escaped characters, then retry; a lease does not clear this refusal. A real path containing those characters remains unsupported while the entry exists."
          ;;
        missing-jq)
          remedy="Install jq so the pool state can be read, then retry; a lease does not clear this refusal."
          ;;
        *)
          remedy="A lease does not clear this refusal; inspect the pool with: (cd '$project' && treehouse status)"
          ;;
      esac
      echo "error: Treehouse pool slot $slot contains task $id's current copy $copy and $FM_TASK_COPY_SLOT_REASON; refusing allocation before treehouse get" >&2
      echo "$remedy" >&2
      return 1
    done
  done
}

# fm_task_copy_preserve holds through the custody record's owner, which in turn
# reads the content rule above.
if ! declare -F fm_custody_write >/dev/null 2>&1; then
  # shellcheck source=bin/fm-custody.sh
  . "$FM_TASK_COPY_LIB_DIR/fm-custody.sh"
fi
