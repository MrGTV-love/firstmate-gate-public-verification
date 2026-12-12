#!/usr/bin/env bash
# fm-merge-prune-lib.sh - the provable-scratch proofs behind bin/fm-merge-prune.sh.
#
# bin/fm-teardown.sh stays the authority. This library is used when
# teardown refused a merged task's pool copy for a reason that may not be real
# unlanded work (a squash-merged copy that teardown calls not landed, or a
# closeout driver's exact-tree refusal; bin/fm-merge-prune.sh names the only
# refusals that reach it), and for the removal of the copy that a successful
# teardown returns to the pool (remove_returned in bin/fm-merge-prune.sh). It
# follows the criteria of the owner's
# treehouse-reap-clean reaper and proves, read live, that the copy holds nothing
# worth keeping. It never forces, discards or hides anything: any proof it
# cannot make keeps the copy. A read that fails (the ignored-file listing, the
# stash listing, the search for nested copies, the listing of a .claude, .tac,
# data or state directory) never counts as finding nothing: it keeps the copy, except that a
# failed stash listing is retried later.
#
# A copy passes only when ALL of these hold, for the task's own copy AND for
# every nested copy found inside it, each checked one by one:
#   - the task's own copy is a Treehouse pool slot of the task's project, by the
#     repo's one test (fm_treehouse_pool_slot in bin/fm-wake-lib.sh, which
#     bin/fm-merge-prune.sh runs before it calls these proofs): the pool's
#     treehouse-state.json sits beside the slot and the slot shares the
#     project's git directory;
#   - git reports no changed or untracked file (every untracked file and every
#     changed submodule counts, whatever status.showUntrackedFiles or
#     diff.ignoreSubmodules says; the one exception is the untracked directory
#     of a nested copy, which is proved on its own and removed before the
#     destroy, fm_mp_remove_unignored_nested) and the copy holds no stash
#     entry of its own work: for a linked worktree of the project, a stash made
#     on another branch of the project is another task's (a linked worktree
#     shares the project's stash list), while a stash made on the copy's branch,
#     or any stash of a detached copy, counts; a nested copy that is an
#     independent clone (its own git directory) shares nothing, so every stash
#     it holds counts;
#   - every commit the copy reads is landed (fm_mp_prove_landed): its HEAD,
#     which is its own checked-out branch, and for an independent clone every
#     local branch too, because removing the clone destroys them; for a linked
#     worktree, other branches of the project are other work. A commit is
#     landed when origin's default branch (after a fetch) already carries its
#     content, or, for the task's own copy, when it is in the merged pull
#     request's head (refs/pull/<n>/head). A commit that is only pushed, such as
#     a follow-up after the merge or the branch of a pull request closed
#     unmerged, is not landed;
#   - every ignored file is scratch (list below), a preserved record, or a
#     symlink; anything else is unique and keeps the copy;
#   - no process has its working directory or an open file inside it, except a
#     system search indexer and the one idle shell of the task's own terminal
#     pane (fm_mp_pane_shell), which is ended with SIGHUP just before the copy is
#     destroyed (fm_mp_end_pane_shell) because treehouse refuses a copy that has
#     a process working inside it.
# Ignored scratch: virtual environments, node_modules, tool and build caches
# (.venv, venv, node_modules, __pycache__, .pytest_cache, .ruff_cache,
# .mypy_cache, .next, graphify-out, .import_linter_cache, *.tsbuildinfo,
# .tac/tmp, .tac/uv-cache), .DS_Store, Firstmate's own hook files, graft's
# generated output (teardown_graft_generated), and
# scripts/hooks/_conformance_manifest.json: the disposable entries of
# teardown_preservable_ignored in bin/fm-teardown-nested-lib.sh, which
# tests/fm-merge-prune.test.sh holds to the same verdict, except two named
# shapes. First: when a project ignores the whole .tac/ directory, teardown
# preserves its children other than tmp and uv-cache, and the prune counts
# rebuildable cache children (.venv, node_modules) as scratch. Second: the prune
# treats these exact paths under data/ and state/ as scratch, which Firstmate's
# own tooling writes during ordinary runs, although teardown preserves them:
# data/command-durations.jsonl,
# data/command-durations.jsonl.lock, state/.omp-live-model,
# state/.omp-turnend-extension-loaded, state/.omp-watch-extension-loaded,
# state/extensions/omp-primary-watch (a directory, and every child of it at any
# depth) and state/guard-events.jsonl. They match by exact path, never by name.
# In a data/, state/ or state/extensions/ that the project ignores as a whole, a
# scratch name such as node_modules is not scratch there, and any other file is
# unique; under a tracked data/ or state/, any other ignored entry outside such a
# directory is judged like one anywhere else. Under .claude and
# .opencode only the hook files, a clone (proved on its own), an entry with a
# scratch name and one exact file, .claude/commit-intent.json, are scratch; any
# other ignored entry there is unique, stricter than teardown. That file is
# scratch only when it is a valid Vernant CommitIntent that is spent
# (fm_mp_commit_intent_spent): its expires_at_iso, with a timezone, is not in
# the future, or its branch equals the task's recorded branch
# (FM_MP_TASK_BRANCH, set by bin/fm-merge-prune.sh before the proofs run).
# Anything else about that file, a failed read or parse included, keeps the
# copy, except that a symlink at that path stays scratch like any ignored
# symlink. The preserve
# list is .claude/bug-evidence (slot-specific closeout records) and
# .claude/channel-outbox (rate files). Before removal those are copied to the
# task's data folder with SHA-256 checksums and verified there.
#
# Each proof sets FM_MP_VERDICT (ok | keep | transient) and FM_MP_REASON. A
# transient verdict (a timed-out process or git read) is retried later; keep is
# a real reason that raises one wake. PR 166 (teardown keeps unique ignored
# files) preserves other ignored files inside teardown's own nested-copy path;
# this fallback is stricter by design and writes to its own preserve directory.
#
# Requires bin/fm-timeout-lib.sh, bin/fm-backend.sh and bin/fm-task-copy-lib.sh to be
# sourced first; sources bin/fm-teardown-nested-lib.sh itself when the caller has
# not.
# Regression coverage: tests/fm-merge-prune.test.sh.

FM_MP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_MP_LIB_DIR/fm-agent-process-lib.sh"
if ! declare -F teardown_graft_generated >/dev/null 2>&1; then
  # shellcheck source=bin/fm-teardown-nested-lib.sh
  . "$FM_MP_LIB_DIR/fm-teardown-nested-lib.sh"
fi
# shellcheck disable=SC2034 # Output globals, read by bin/fm-merge-prune.sh.
FM_MP_VERDICT=
# shellcheck disable=SC2034 # Output globals, read by bin/fm-merge-prune.sh.
FM_MP_REASON=
# shellcheck disable=SC2034 # Output global, read by bin/fm-merge-prune.sh.
FM_MP_PANE_SHELL=
# shellcheck disable=SC2034 # State between passes of fm_mp_prove_git, set by its fetching mode.
FM_MP_PR_HEAD=
# "<copy><TAB><branch>" lines: copies whose origin default a fetching pass read and fetched.
FM_MP_DEFAULTS=
FM_MP_DEFAULT=
FM_MP_PRESERVE=()
FM_MP_NESTED=()
FM_MP_TREE_PIDS=()
FM_MP_TREE_PARENTS=()

# A bound for one external call. Calibrated by bin/fm-duration.py limit when the
# host has samples for the key; otherwise the fallback, in seconds.
fm_mp_limit() {  # <key> <fallback-seconds>
  python3 "$FM_MP_LIB_DIR/fm-duration.py" limit "$1" --fallback "$2" --percentile 99 --margin 3 2>/dev/null \
    || printf '%s' "$2"
}

# Names that are scratch wherever they appear as an ignored entry.
fm_mp_scratch_name() {  # <basename>
  case "$1" in
    .venv|venv|node_modules|__pycache__|.pytest_cache|.ruff_cache|.mypy_cache) return 0 ;;
    .DS_Store|.fm-grok-turnend|.fm-kimi-turnend) return 0 ;;
    .next|graphify-out|.import_linter_cache|*.tsbuildinfo) return 0 ;;
  esac
  return 1
}

fm_mp_real() {  # <path> -> physical path on stdout
  (cd "$1" 2>/dev/null && pwd -P)
}

# Paths of copies nested strictly inside <copy>: any directory below it that
# holds its own .git, other than a tracked submodule. Dependency and
# environment trees are searched too: a clone there holds work like any other.
fm_mp_find_nested() {  # <real-copy>; fills FM_MP_NESTED; 1 when a read failed
  local copy=$1 gitpath dir sub gitlinks found
  FM_MP_NESTED=()
  if ! gitlinks=$(set -o pipefail; git -C "$copy" ls-files -s 2>/dev/null | sed -n 's/^160000 [0-9a-f]* [0-9]\t//p'); then
    fm_mp_verdict keep "cannot list the tracked files of $copy"
    return 1
  fi
  if ! found=$(set -o pipefail; find "$copy" \
    -path "$copy/.git" -prune -o \
    -name .git -prune -print0 2>/dev/null | tr '\0' '\n'); then
    fm_mp_verdict keep "cannot search $copy for nested copies"
    return 1
  fi
  while IFS= read -r gitpath; do
    [ -n "$gitpath" ] || continue
    dir=${gitpath%/.git}
    sub=${dir#"$copy"/}
    if [ -n "$gitlinks" ] && grep -Fxq -- "$sub" <<<"$gitlinks"; then
      continue
    fi
    FM_MP_NESTED+=("$dir")
  done <<EOF
$found
EOF
}

fm_mp_verdict() {  # <ok|keep|transient> <reason>
  # shellcheck disable=SC2034 # Output globals, read by bin/fm-merge-prune.sh.
  FM_MP_VERDICT=$1
  # shellcheck disable=SC2034 # Output globals, read by bin/fm-merge-prune.sh.
  FM_MP_REASON=$2
}

# The stash entries made on this copy's work, counted on stdout. Git names the
# branch a stash was made on in its message ("WIP on <branch>: ..." or "On
# <branch>: ..."), and a linked worktree shares its stash list with the project,
# so in the own scope a stash that names another branch is not this copy's. A
# detached copy, a stash made with no branch, and a message that names no branch
# all count. In the all scope (an independent clone, which shares nothing with
# the project) every entry counts. Returns 1 when git cannot list the stash
# entries.
fm_mp_own_stashes() {  # <real-copy> [<own|all>]
  local copy=$1 scope=${2:-all} branch subject name n=0 listing
  branch=$(git -C "$copy" symbolic-ref -q --short HEAD 2>/dev/null) || branch=
  listing=$(git -C "$copy" stash list --format=%gs 2>/dev/null) || return 1
  while IFS= read -r subject; do
    [ -n "$subject" ] || continue
    if [ "$scope" = all ]; then n=$((n + 1)); continue; fi
    name=
    case "$subject" in
      "WIP on "*) name=${subject#"WIP on "} ;;
      "On "*) name=${subject#"On "} ;;
    esac
    name=${name%%:*}
    if [ -z "$branch" ] || [ -z "$name" ] || [ "$name" = "(no branch)" ] || [ "$name" = "$branch" ]; then
      n=$((n + 1))
    fi
  done <<EOF
$listing
EOF
  printf '%s' "$n"
}

# Status, stash and landed-commit proofs for one copy (fm_mp_prove_landed).
# <pr-number> is empty for a nested copy; the task's own copy passes it so a
# squash-merged pull request's head counts as landing proof. The default mode
# fetches the pull request's head first and leaves it in FM_MP_PR_HEAD, and
# fetches origin's default branch when a commit needs it (fm_mp_default_branch).
# The nofetch mode makes no network call: it reuses what an earlier fetching
# pass left, so a pass made while the project lock is held can never wait on a
# hung remote. The own scope reads only this copy's work (its HEAD and its own
# branch's stashes) and
# is for a linked worktree of the project; the all scope, the default, also
# reads every local branch and every stash, and is for an independent clone.
# A clone that fm_mp_find_nested found (FM_MP_NESTED, which the caller fills
# first) shows in the status of the copy that holds it as one untracked
# directory, "?? <path>/". That line alone is not counted: the clone is proved on
# its own. Every other untracked file still is.
fm_mp_prove_git() {  # <real-copy> [<pr-number>] [nofetch] [<own|all>]
  local copy=$1 prn=${2:-} mode=${3:-fetch} scope=${4:-all} top dirty stashes prsha='' withhead=1 nested headref
  if ! top=$(git -C "$copy" rev-parse --show-toplevel 2>/dev/null) || [ "$(fm_mp_real "$top")" != "$copy" ]; then
    fm_mp_verdict keep "$copy is not a git work tree root"
    return 1
  fi
  if ! dirty=$(git -C "$copy" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null); then
    fm_mp_verdict transient "git status failed in $copy"
    return 1
  fi
  for nested in ${FM_MP_NESTED[@]+"${FM_MP_NESTED[@]}"}; do
    case "$nested" in
      "$copy"/*) [ -z "$dirty" ] || dirty=$(printf '%s\n' "$dirty" | grep -Fxv -- "?? ${nested#"$copy"/}/") ;;
    esac
  done
  if [ -n "$dirty" ]; then
    fm_mp_verdict keep "$copy has changed or untracked files ($(printf '%s\n' "$dirty" | wc -l | tr -d ' ') entries, first: $(printf '%s\n' "$dirty" | sed -n 1p))"
    return 1
  fi
  if ! stashes=$(fm_mp_own_stashes "$copy" "$scope"); then
    fm_mp_verdict transient "git stash list failed in $copy"
    return 1
  fi
  if [ "$stashes" != 0 ]; then
    fm_mp_verdict keep "$copy holds $stashes stash entries of its own work"
    return 1
  fi
  if [ "$mode" = nofetch ]; then
    [ -z "$prn" ] || prsha=$FM_MP_PR_HEAD
  else
    if [ -n "$prn" ]; then
      FM_MP_PR_HEAD=
      if fm_run_timed "$(fm_mp_limit merge-prune.fetch 120)" git -C "$copy" fetch -q origin "refs/pull/$prn/head" </dev/null >/dev/null 2>&1; then
        prsha=$(git -C "$copy" rev-parse -q --verify FETCH_HEAD 2>/dev/null) || prsha=
        FM_MP_PR_HEAD=$prsha
      fi
    fi
  fi
  # A repository whose HEAD names a branch that does not exist yet (an empty
  # `git init`) has no commit to compare. Only that case, and only for a nested
  # copy, leaves HEAD out. A detached HEAD, a HEAD at a missing object and every
  # repository with a commit are judged as before; the branches of the all scope
  # are still compared.
  if [ -z "$prn" ] && headref=$(git -C "$copy" symbolic-ref -q HEAD 2>/dev/null) \
    && ! git -C "$copy" rev-parse -q --verify "$headref" >/dev/null 2>&1; then
    withhead=0
  fi
  fm_mp_prove_landed "$copy" "$prn" "$prsha" "$scope" "$withhead" "$mode"
}

# Sets FM_MP_DEFAULT to the branch that is origin's default for <real-copy>. A
# fetching pass asks origin and fetches that branch, and records it only when
# both worked; the nofetch mode only reads that record. 1 when there is none.
fm_mp_default_branch() {  # <real-copy> <fetch|nofetch>
  local copy=$1 name line
  FM_MP_DEFAULT=
  if [ "$2" != nofetch ]; then
    name=$(fm_task_copy_origin_default "$copy" fm_run_timed "$(fm_mp_limit merge-prune.fetch 120)") || return 1
    fm_run_timed "$(fm_mp_limit merge-prune.fetch 120)" git -C "$copy" fetch -q origin "+refs/heads/$name:refs/remotes/origin/$name" </dev/null >/dev/null 2>&1 || return 1
    FM_MP_DEFAULTS="$copy"$'\t'"$name"$'\n'"$FM_MP_DEFAULTS"
  fi
  while IFS= read -r line; do
    case "$line" in
      "$copy"$'\t'*)
        FM_MP_DEFAULT=${line##*$'\t'}
        return 0
        ;;
    esac
  done <<< "$FM_MP_DEFAULTS"
  return 1
}

# A nested copy that the project's .gitignore does not cover shows in the status
# of the copy that holds it as one untracked directory, "?? <path>/".
# fm_mp_prove_git does not count that line, because the nested copy is proved on
# its own, but `treehouse destroy` counts it as dirt and refuses the slot. So
# each such nested copy of <real-copy> (FM_MP_NESTED, already proved) is removed
# first: an independent clone with its directory, a linked worktree with a plain
# `git worktree remove`, never forced. A clone inside an independent clone goes
# with it. One that git refuses to remove, or that cannot be removed, keeps the
# copy.
fm_mp_remove_unignored_nested() {  # <real-copy>
  local copy=$1 n status common
  if ! status=$(git -C "$copy" status --porcelain --untracked-files=all 2>/dev/null); then
    fm_mp_verdict keep "git status failed in $copy"
    return 1
  fi
  for n in ${FM_MP_NESTED[@]+"${FM_MP_NESTED[@]}"}; do
    grep -Fxq -- "?? ${n#"$copy"/}/" <<<"$status" || continue
    if [ -d "$n/.git" ]; then
      rm -rf -- "$n" 2>/dev/null
    elif common=$(git -C "$n" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
      git --git-dir="$common" worktree remove "$n" >/dev/null 2>&1
    fi
    if [ -e "$n" ]; then
      fm_mp_verdict keep "could not remove the nested copy $n, which the status of $copy shows as an untracked directory"
      return 1
    fi
  done
  return 0
}

# Every commit the copy's scope reads must be landed: its HEAD and, for the all
# scope, every local branch, because removing an independent clone destroys
# them. Work that is only pushed, such as a follow-up commit after the merge or a
# branch of a pull request closed unmerged, is not landed: a branch can also be
# deleted on the forge after its pull request was closed unmerged, so no
# remote-tracking ref counts. It must be proved here before anything is stopped
# or destroyed. A commit is landed when it is in the merged pull request's
# head (the task's own copy only), or when origin's default branch, as read and
# fetched by fm_mp_default_branch, already carries its content by
# bin/fm-task-copy-lib.sh's one merge-tree rule, which is what a squash merge
# leaves. A local branch proves nothing: an independent clone advances its own.
# A read that fails proves nothing and keeps the copy.
fm_mp_prove_landed() {  # <real-copy> <pr-number-or-empty> <merged-pr-head-or-empty> <own|all> <with-head:0|1> <fetch|nofetch>
  local copy=$1 prn=$2 prsha=$3 scope=$4 withhead=$5 mode=$6 tips='' listing tip what proved=' ' resolved=0
  if [ "$withhead" = 1 ]; then
    if ! tip=$(git -C "$copy" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null); then
      fm_mp_verdict keep "cannot read the HEAD of $copy"
      return 1
    fi
    tips="$tip HEAD"$'\n'
  fi
  if [ "$scope" = all ]; then
    if ! listing=$(git -C "$copy" for-each-ref --format='%(objectname) branch %(refname:short)' refs/heads/ 2>/dev/null); then
      fm_mp_verdict keep "cannot list the branches of $copy"
      return 1
    fi
    tips=$tips$listing
  fi
  while read -r tip what; do
    [ -n "$tip" ] || continue
    case "$proved" in *" $tip "*) continue ;; esac
    if [ -n "$prsha" ] && git -C "$copy" merge-base --is-ancestor "$tip" "$prsha" 2>/dev/null; then
      proved="$proved$tip "
      continue
    fi
    if [ "$resolved" = 0 ]; then
      if ! git -C "$copy" remote get-url origin >/dev/null 2>&1; then
        fm_mp_verdict keep "cannot compare $copy with its default branch: it has no origin"
        return 1
      fi
      if ! fm_mp_default_branch "$copy" "$mode"; then
        fm_mp_verdict transient "cannot compare $copy with its default branch: origin's default branch could not be read and fetched"
        return 1
      fi
      if ! fm_task_copy_resolve_default "$copy" "$copy" "$FM_MP_DEFAULT" no-fetch; then
        fm_mp_verdict keep "cannot compare $copy with its default branch: $FM_TASK_COPY_UNASKED"
        return 1
      fi
      resolved=1
    fi
    if fm_task_copy_content_in_resolved "$copy" "$tip"; then
      proved="$proved$tip "
      continue
    fi
    if [ -n "$prn" ]; then
      fm_mp_verdict keep "$copy has commits that are not in the merged pull request: its $what ${tip:0:12} is not in the pull request's head and the default branch does not carry its content"
    else
      fm_mp_verdict keep "$copy has commits that are not landed: its $what ${tip:0:12} is in no merged pull request and the default branch does not carry its content"
    fi
    return 1
  done <<EOF
$tips
EOF
  return 0
}

# Classify every ignored entry of one copy. Fills FM_MP_PRESERVE with the
# copy-relative preserve-list paths; keeps the copy on the first unique entry.
fm_mp_prove_ignored() {  # <real-copy>
  local copy=$1 entry rel listing
  FM_MP_PRESERVE=()
  if ! listing=$(set -o pipefail; git -C "$copy" ls-files -o -i --exclude-standard --directory -z 2>/dev/null | tr '\0' '\n'); then
    fm_mp_verdict keep "cannot list ignored files in $copy"
    return 1
  fi
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    rel=${entry%/}
    fm_mp_classify_entry "$copy" "$rel" || return 1
  done <<EOF
$listing
EOF
  return 0
}

# The exact paths under data/ or state/ that Firstmate's own tooling
# writes during ordinary runs. A file-valued path must be a regular file; the
# omp-primary-watch extension directory and everything below it, at any depth,
# are scratch only when that path is a directory. Matched by exact relative path,
# never by basename.
fm_mp_tooling_path() {  # <real-copy> <relative-path>
  case "$2" in
    data/command-durations.jsonl|data/command-durations.jsonl.lock \
      |state/.omp-live-model|state/.omp-turnend-extension-loaded|state/.omp-watch-extension-loaded \
      |state/guard-events.jsonl)
      [ -f "$1/$2" ] && [ ! -L "$1/$2" ]
      return
      ;;
    state/extensions/omp-primary-watch)
      [ -d "$1/$2" ] && [ ! -L "$1/$2" ]
      return
      ;;
    state/extensions/omp-primary-watch/*)
      [ -d "$1/state/extensions/omp-primary-watch" ] && [ ! -L "$1/state/extensions/omp-primary-watch" ]
      return
      ;;
  esac
  return 1
}

# The task's recorded ship branch, set by bin/fm-merge-prune.sh before the
# proofs run. Empty matches no intent.
FM_MP_TASK_BRANCH=${FM_MP_TASK_BRANCH-}

# Whether the file at <path> is a Vernant CommitIntent that is spent: a regular
# file whose JSON is an object with artifacttype CommitIntent, non-blank string
# schemaversion, branch and head_sha, owned_paths and validators that are each
# a non-empty list of non-blank strings, every owned_paths item repo-relative
# (not absolute, no .. part, not empty or .), and an ISO-8601 expires_at_iso
# with a timezone (the checks of Vernant's own reader,
# scripts/hooks/commit_intent.py), and that has expired (expires_at <= now, UTC)
# or names FM_MP_TASK_BRANCH exactly. The expiry is read as that reader's
# _parse_expiry reads it on its required Python (3.12 or later): a non-blank
# string through datetime.fromisoformat (after "Z" becomes "+00:00"), which
# must carry a timezone. That function accepts fewer forms before Python 3.11,
# so when the prune's own python3 is older than 3.11 it does not judge the
# expiry: it returns 1 and sets FM_MP_INTENT_WHY to say why.
# The file is only read, from its path. Any other result, a read or parse
# failure included, is 1.
FM_MP_INTENT_WHY=
fm_mp_commit_intent_spent() {  # <path>
  local rc=0
  FM_MP_INTENT_WHY=
  python3 -I -c 'import sys; sys.exit(3 if sys.version_info < (3, 11) else 0)' >/dev/null 2>&1 || rc=$?
  if [ "$rc" = 3 ]; then
    FM_MP_INTENT_WHY="the prune's python3 is older than 3.11, so it does not judge the expiry"
  fi
  [ "$rc" = 0 ] || return 1
  python3 -I - "$1" "${FM_MP_TASK_BRANCH-}" <<'PY' >/dev/null 2>&1
import datetime, json, os, pathlib, stat, sys
path, task_branch = sys.argv[1], sys.argv[2]
try:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            sys.exit(1)
        raw = b""
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            raw += chunk
    finally:
        os.close(fd)
    doc = json.loads(raw.decode("utf-8"))
    if not isinstance(doc, dict) or doc.get("artifacttype") != "CommitIntent":
        sys.exit(1)
    for key in ("schemaversion", "branch", "head_sha"):
        value = doc.get(key)
        if not isinstance(value, str) or not value.strip():
            sys.exit(1)
    for key in ("owned_paths", "validators"):
        value = doc.get(key)
        if not isinstance(value, list) or not value or not all(isinstance(item, str) and item.strip() for item in value):
            sys.exit(1)
    for item in doc["owned_paths"]:
        rel = item.strip()
        if rel.startswith("./"):
            rel = rel[2:]
        pure = pathlib.PurePosixPath(rel)
        if pure.is_absolute() or ".." in pure.parts or pure.as_posix() in ("", "."):
            sys.exit(1)
    stamp = doc.get("expires_at_iso")
    if not isinstance(stamp, str) or not stamp.strip():
        sys.exit(1)
    expires = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    if expires.tzinfo is None:
        sys.exit(1)
    now = datetime.datetime.now(datetime.timezone.utc)
    if expires.astimezone(datetime.timezone.utc) <= now:
        sys.exit(0)
    sys.exit(0 if task_branch and doc["branch"] == task_branch else 1)
except SystemExit:
    raise
except BaseException:
    sys.exit(1)
PY
}

# One ignored entry: scratch (return 0), preserved (recorded, return 0), or
# unique (keep verdict, return 1). Directories that may hold both kinds are
# opened one level at a time. The third argument is set for a child reached by
# opening an ignored data, state or state/extensions directory.
fm_mp_classify_entry() {  # <real-copy> <relative-path> [from-opened]
  local copy=$1 rel=$2 from_opened=${3:-} name child n children sub=
  name=${rel##*/}
  if [ -L "$copy/$rel" ] || teardown_graft_generated "$copy" "$rel"; then
    return 0
  fi
  case "$rel" in
    .claude/bug-evidence|.claude/bug-evidence/*|.claude/channel-outbox|.claude/channel-outbox/*)
      case "$rel" in
        .claude/bug-evidence|.claude/channel-outbox) FM_MP_PRESERVE+=("$rel") ;;
        *)
          # A file inside a preserved directory is covered by the directory.
          n=${rel#.claude/}
          n=${n%%/*}
          case " ${FM_MP_PRESERVE[*]-} " in
            *" .claude/$n "*) ;;
            *) FM_MP_PRESERVE+=(".claude/$n") ;;
          esac
          ;;
      esac
      return 0
      ;;
    .claude|.opencode|.claude/worktrees|.opencode/plugins|.tac|data|state|state/extensions)
      if [ -d "$copy/$rel" ]; then
        if ! children=$(ls -A "$copy/$rel" 2>/dev/null); then
          fm_mp_verdict keep "cannot list $rel in $copy"
          return 1
        fi
        case "$rel" in data|state|state/extensions) sub=opened ;; esac
        while IFS= read -r child; do
          [ -n "$child" ] || continue
          fm_mp_classify_entry "$copy" "$rel/$child" "$sub" || return 1
        done <<EOF
$children
EOF
        return 0
      fi
      ;;
    .tac/tmp|.tac/tmp/*|.tac/uv-cache|.tac/uv-cache/*) return 0 ;;
    scripts/hooks/_conformance_manifest.json) return 0 ;;
    # Firstmate's own hook files, and a clone under .claude/worktrees, which the
    # search for nested copies proves on its own.
    .claude/settings.local.json|.opencode/plugins/fm-busy-state.js) return 0 ;;
    # The one exact path of a spent Vernant CommitIntent; a symlink there returned
    # above, and any other shape of that file falls through to the keep verdict
    # below.
    .claude/commit-intent.json)
      if fm_mp_commit_intent_spent "$copy/$rel"; then
        return 0
      fi
      if [ -n "$FM_MP_INTENT_WHY" ]; then
        fm_mp_verdict keep "$copy holds $rel and $FM_MP_INTENT_WHY"
        return 1
      fi
      ;;
    .claude/worktrees/*)
      if [ -e "$copy/$rel/.git" ]; then
        return 0
      fi
      ;;
    # The exact tooling paths are scratch however they were reached. Inside an
    # ignored data or state that was opened, nothing else is: the generic
    # scratch-name rule below applies only to entries git lists one by one.
    data/*|state/*)
      if fm_mp_tooling_path "$copy" "$rel"; then
        return 0
      fi
      if [ -n "$from_opened" ]; then
        fm_mp_verdict keep "$copy holds an ignored file that is neither scratch nor on the preserve list: $rel"
        return 1
      fi
      ;;
  esac
  if fm_mp_scratch_name "$name"; then
    return 0
  fi
  fm_mp_verdict keep "$copy holds an ignored file that is neither scratch nor on the preserve list: $rel"
  return 1
}

# A process with a working directory or an open file under <real-copy> keeps it.
# lsof is the same probe treehouse-reap-clean uses (minus system search
# indexers and the task's own idle pane shell, below); a missing probe cannot
# prove absence and keeps the copy, a probe that times out is retried later.
# The one idle pane shell that passes is left in FM_MP_PANE_SHELL for the caller
# to end; a second one keeps the copy.
fm_mp_prove_unused() {  # <real-copy> [<pane-pid>]
  local copy=$1 pane=${2:-} out rc=0 kept pid errfile err
  FM_MP_PANE_SHELL=
  if ! command -v lsof >/dev/null 2>&1; then
    fm_mp_verdict keep "cannot prove no process uses $copy: lsof is not installed"
    return 1
  fi
  if ! errfile=$(mktemp "${TMPDIR:-/tmp}/fm-mp-lsof.XXXXXX" 2>/dev/null); then
    fm_mp_verdict transient "process check of $copy could not record its messages"
    return 1
  fi
  out=$(fm_run_timed "$(fm_mp_limit merge-prune.lsof 90)" lsof +D "$copy" -t 2>"$errfile" </dev/null) || rc=$?
  err=$(sed -n 1p "$errfile" 2>/dev/null | tr -d '\r' | cut -c1-120)
  rm -f "$errfile"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    fm_mp_verdict transient "process check of $copy timed out"
    return 1
  fi
  # lsof exits 1 with no output and no message when nothing is open (it also
  # does so when something is, so the exit status alone proves nothing). An
  # error exit or a message is a probe that failed, whether or not it listed
  # pids: it did not read the whole copy, so it cannot show that no other
  # process holds it. Only a clean read proves "unused".
  if [ "$rc" -gt 1 ] || [ -n "$err" ]; then
    fm_mp_verdict transient "process check of $copy failed (exit $rc${err:+: $err})"
    return 1
  fi
  out=$(printf '%s\n' "$out" | sort -u | tr '\n' ' ')
  out=${out% }
  kept=
  for pid in $out; do
    if fm_mp_indexer_pid "$pid"; then
      :
    elif [ -z "$FM_MP_PANE_SHELL" ] && fm_mp_pane_shell "$pid" "$pane" "$copy"; then
      FM_MP_PANE_SHELL=$pid
    else
      kept="${kept:+$kept }$pid"
    fi
  done
  if [ -n "$kept" ]; then
    FM_MP_PANE_SHELL=
    fm_mp_verdict keep "process(es) inside $copy: $kept"
    return 1
  fi
  return 0
}

# A job running in the task's own terminal pane keeps the copy. Teardown ends a
# process working at the copy root, so this runs before teardown: under the
# pane's process (<pane-pid>), any process that is not a shell, not the worker's
# agent (fm_agent_process_classify), not started by it and not a wrapper the
# agent runs under, and whose working directory is inside <real-copy>, keeps it.
# The finished worker's agent is teardown's to stop. No pane pid (any backend
# but tmux and herdr, or a pane that cannot be read) checks nothing here.
fm_mp_prove_pane_idle() {  # <real-copy> <pane-pid>
  local copy=$1 pane=${2:-} p n comm args cwd agents=' ' worker=' ' kept=
  FM_MP_TREE_PIDS=()
  FM_MP_TREE_PARENTS=()
  [ -n "$pane" ] || return 0
  if ! fm_mp_read_pane_tree "$pane"; then
    fm_mp_verdict transient "process check of the task's terminal pane failed"
    return 1
  fi
  [ "${#FM_MP_TREE_PIDS[@]}" -gt 0 ] || return 0
  for p in "${FM_MP_TREE_PIDS[@]}"; do
    comm=$(ps -o comm= -p "$p" 2>/dev/null) || continue
    args=$(ps -o args= -p "$p" 2>/dev/null) || args=
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$p")" = agent ] || continue
    agents="$agents$p "
    # The agent and every process it runs under, up to the pane.
    n=$p
    while [ -n "$n" ]; do
      worker="$worker$n "
      [ "$n" != "$pane" ] || break
      n=$(fm_mp_tree_parent "$n")
    done
  done
  for p in "${FM_MP_TREE_PIDS[@]}"; do
    case "$worker" in *" $p "*) continue ;; esac
    # A process the agent started is teardown's, like the agent.
    n=$(fm_mp_tree_parent "$p")
    while [ -n "$n" ]; do
      case "$agents" in *" $n "*) break ;; esac
      [ "$n" != "$pane" ] || { n=; break; }
      n=$(fm_mp_tree_parent "$n")
    done
    [ -z "$n" ] || continue
    comm=$(ps -o comm= -p "$p" 2>/dev/null) || continue
    comm=$(printf '%s' "$comm" | tr -d '[:space:]')
    [ "$(fm_agent_process_classify_name "$comm")" != shell ] || continue
    cwd=$(lsof -a -d cwd -p "$p" -Fn 2>/dev/null </dev/null | sed -n 's/^n//p' | sed -n 1p)
    case "$cwd" in "$copy"|"$copy"/*) kept="${kept:+$kept }$p" ;; esac
  done
  if [ -n "$kept" ]; then
    fm_mp_verdict keep "process(es) inside $copy running in the task's terminal pane: $kept"
    return 1
  fi
  return 0
}

# The process tree under <pane-pid> (the pane's shell and every descendant),
# read into FM_MP_TREE_PIDS and FM_MP_TREE_PARENTS; empty when that process is
# gone. Returns 1 when the process table cannot be read, or was read only in
# part (ps failed after printing rows).
fm_mp_read_pane_tree() {  # <pane-pid>
  local table tree p n
  FM_MP_TREE_PIDS=()
  FM_MP_TREE_PARENTS=()
  # The table is read whole, and a read that failed is not used even if it
  # printed rows: the row of a live agent may be the one that is missing.
  table=$(ps -axo pid=,ppid= 2>/dev/null) || return 1
  [ -n "$table" ] || return 1
  tree=$(printf '%s\n' "$table" | awk -v root="$1" '
    { parent[$1] = $2; kids[$2] = kids[$2] " " $1 }
    END {
      if (!(root in parent)) exit 0
      q[1] = root; n = 1
      for (i = 1; i <= n; i++) {
        print q[i], parent[q[i]]
        c = split(kids[q[i]], k, " ")
        for (j = 1; j <= c; j++) q[++n] = k[j]
      }
    }') || return 1
  while read -r p n; do
    [ -z "$p" ] || { FM_MP_TREE_PIDS+=("$p"); FM_MP_TREE_PARENTS+=("$n"); }
  done <<EOF
$tree
EOF
}

# Whether the task's terminal pane positively shows no live agent: its shell
# pid is read (fm_mp_pane_pid, tmux and herdr) and every process in its tree is
# a shell (fm_agent_process_classify). An agent, any other process, a pane that
# cannot be read, a gone pane or a process that cannot be read proves nothing.
fm_mp_pane_agent_gone() {  # <meta-file>
  local pane p comm args
  pane=$(fm_mp_pane_pid "$1")
  [ -n "$pane" ] || return 1
  fm_mp_read_pane_tree "$pane" || return 1
  [ "${#FM_MP_TREE_PIDS[@]}" -gt 0 ] || return 1
  for p in "${FM_MP_TREE_PIDS[@]}"; do
    comm=$(ps -o comm= -p "$p" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$p" 2>/dev/null) || return 1
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$p")" = shell ] || return 1
  done
}

# The parent of <pid> in the pane's process tree that fm_mp_prove_pane_idle read;
# nothing outside it.
fm_mp_tree_parent() {  # <pid>
  local i
  for i in "${!FM_MP_TREE_PIDS[@]}"; do
    [ "${FM_MP_TREE_PIDS[$i]}" != "$1" ] || { printf '%s' "${FM_MP_TREE_PARENTS[$i]}"; return 0; }
  done
}

# A system search indexer (macOS Spotlight) holds a recently written tree open
# for as long as a minute while it reads it. It only reads, deleting the tree
# under it harms nothing, and counting it would keep nearly every fresh copy on a
# Mac. It and the task's own pane shell (fm_mp_pane_shell, which is ended before
# the destroy) are the deliberate exceptions to "no process inside" (named in
# docs/configuration.md); any other process, whatever it does, keeps the copy.
fm_mp_indexer_pid() {  # <pid>
  local comm
  comm=$(ps -o comm= -p "$1" 2>/dev/null) || return 1
  comm=${comm##*/}
  case "$comm" in
    mdworker|mdworker_shared|mds|mds_stores|mdsync) return 0 ;;
  esac
  return 1
}

# The pid of the shell that the task's terminal pane was started with, for the
# backends that report it (tmux, herdr); nothing for any other backend or when
# the pane cannot be read, which exempts nothing.
fm_mp_pane_pid() {  # <meta-file>
  local meta=$1 target out wid pid=
  target=$(fm_backend_target_of_meta "$meta") || return 0
  case "$(fm_backend_of_meta "$meta")" in
    tmux)
      out=$(fm_run_timed "$(fm_mp_limit merge-prune.pane-pid 15)" tmux list-windows -t "=${target%%:*}" -F '#{window_id}|#{window_name}' 2>/dev/null </dev/null) || out=
      wid=$(printf '%s\n' "$out" \
        | awk -F'|' -v w="${target#*:}" '{ n = substr($0, length($1) + 2) } n == w || $1 == w { c++; id = $1 } END { if (c == 1) print id }') || wid=
      [ -z "$wid" ] || pid=$(fm_run_timed "$(fm_mp_limit merge-prune.pane-pid 15)" tmux display-message -p -t "$wid" '#{pane_pid}' 2>/dev/null </dev/null) || pid=
      ;;
    herdr)
      # shellcheck disable=SC2016 # The single-quoted bash -c program expands its own positional arguments.
      out=$(fm_run_timed "$(fm_mp_limit merge-prune.pane-process-info 30)" bash -c '. "$1/fm-backend.sh" && fm_backend_source herdr && fm_backend_herdr_cli "$2" pane process-info --pane "$3"' \
        _ "$FM_MP_LIB_DIR" "${target%%:*}" "${target#*:}" 2>/dev/null </dev/null) || out=
      pid=$(printf '%s' "$out" | jq -r --arg pane "${target#*:}" \
        'select(.result.process_info.pane_id == $pane) | .result.process_info.shell_pid // empty' 2>/dev/null) || pid=
      ;;
  esac
  case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  [ "$pid" -gt 1 ] || return 0
  printf '%s' "$pid"
}

# Whether <pid> is the task's own pane shell: an idle shell that the pane keeps
# in the copy after its agent exits. Only a recognized shell whose working
# directory is inside <real-copy>, with no child process, that is a strict
# descendant of <pane-pid> qualifies. A build, an editor, a test, or a shell
# running one is not it.
fm_mp_pane_shell() {  # <pid> <pane-pid> <real-copy>
  local pid=$1 pane=${2:-} copy=$3 comm cwd table
  [ -n "$pane" ] || return 1
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
  comm=$(printf '%s' "$comm" | tr -d '[:space:]')
  [ "$(fm_agent_process_classify_name "$comm")" = shell ] || return 1
  cwd=$(lsof -a -d cwd -p "$pid" -Fn 2>/dev/null </dev/null | sed -n 's/^n//p' | sed -n 1p)
  case "$cwd" in "$copy"|"$copy"/*) ;; *) return 1 ;; esac
  table=$(ps -axo pid=,ppid= 2>/dev/null) || return 1
  [ -n "$table" ] || return 1
  printf '%s\n' "$table" | awk -v p="$pid" -v pane="$pane" '
    { parent[$1] = $2; if ($2 == p) child = 1 }
    END {
      if (child) exit 1
      p = parent[p]
      for (n = 0; p > 1 && n < 64; n++) {
        if (p == pane) exit 0
        p = parent[p]
      }
      exit 1
    }'
}

# End the pane's idle shell with SIGHUP, the way closing its terminal would, and
# wait up to <seconds> for it to go. It is proved again right before the signal;
# a process that is not that shell any more, or a shell that does not go, returns
# 1 and nothing stronger than SIGHUP is ever sent. The pane itself stays open on
# its outer shell. The caller has stopped the agent first.
fm_mp_end_pane_shell() {  # <pid> <pane-pid> <real-copy> <seconds>
  local pid=$1 waited=0
  kill -0 "$pid" 2>/dev/null || return 0
  fm_mp_pane_shell "$1" "$2" "$3" || return 1
  kill -HUP "$pid" 2>/dev/null || return 1
  while kill -0 "$pid" 2>/dev/null; do
    [ "$waited" -lt "$4" ] || return 1
    sleep 1
    waited=$((waited + 1))
  done
}

# Copy one preserve-list path with checksums. <dest-dir> receives the tree under
# its copy-relative path plus SHA256SUMS; the copy is verified before returning.
# A path with no regular file has nothing to checksum and nothing to verify.
fm_mp_preserve_one() {  # <real-copy> <relative-path> <dest-dir>
  local copy=$1 rel=$2 dest=$3 file
  mkdir -p "$dest/$(dirname "$rel")" || return 1
  cp -Rp "$copy/$rel" "$dest/$rel" || return 1
  (
    cd "$copy" || exit 1
    while IFS= read -r -d '' file; do
      shasum -a 256 -- "$file" || exit 1
    done < <(find "$rel" -type f -print0 | LC_ALL=C sort -z)
  ) >> "$dest/SHA256SUMS" || return 1
  [ ! -s "$dest/SHA256SUMS" ] || (cd "$dest" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1) || return 1
}
