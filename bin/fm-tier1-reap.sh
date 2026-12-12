#!/usr/bin/env bash
# fm-tier1-reap.sh - bounded retention reaper for Tier 1 agent-state and cache buckets.
#
# Usage:
#   fm-tier1-reap.sh [options]
#
# Options:
#   --apply                  Remove entries that pass every safety check (default is dry-run).
#   --min-age-hours N        Minimum age in hours for non-session buckets (integer >= 6,
#                            no leading zero, at most 6 digits; overrides per-bucket
#                            defaults of 24h or 48h).
#   --session-age-hours N    Minimum age in hours for omp-sessions (integer >= 24, no
#                            leading zero, at most 6 digits; default 168 / 7d).
#   --bucket NAME            Only inspect the named bucket (repeatable).
#   -h, --help               Print this usage header.
#
# Buckets (complementing PR #423's /private/tmp and ~/tmp scratch reaper):
#   claude-tmp         ${FM_TIER1_TMPDIR:-/private/tmp}/claude-<uid>/*   (default 24h)
#   claude-jobs        ${FM_TIER1_CLAUDE_DIR:-$HOME/.claude}/jobs/*      (default 24h)
#   claude-telemetry   ${FM_TIER1_CLAUDE_DIR:-$HOME/.claude}/logs/harness-telemetry/* (default 48h)
#   omp-sessions       ${FM_TIER1_OMP_DIR:-$HOME/.omp}/agent/sessions/<project>/* (default 168h / 7d)
#   graft-projects     ${FM_TIER1_GRAFT_CACHE:-$HOME/.cache/graft}/projects/* (default 48h)
#   uv-cache           ${FM_TIER1_UV_CACHE:-$HOME/.cache/uv} (advisory-only; never auto-mutated)
#   go-build-cache     ${FM_TIER1_GO_CACHE:-$HOME/Library/Caches/go-build}/[0-9a-f][0-9a-f] (default 48h)
#   state-hygiene      Bounded top-level dead lock owners/tombs and orphaned
#                      .home-summary.json.?*/.home-summary-error.?* temps in
#                      local Firstmate state dirs and their .home-summary-stage/,
#                      plus staged .home-input.json.?* temps there (default 1800s;
#                      excludes top-level .home-input.*)
#
# Hard safety invariants (checked in order; every check fails closed):
#   1. Control-character names are never touched (`control-character-name`).
#   2. Symlinks, sockets, and FIFOs are never touched (`special-file`), and any
#      directory tree containing a socket, FIFO, or nested symlink is kept
#      (`contains-special-file`).
#   3. Daemon and socket names (`com.apple.*`, `cc-socks`, `cc-daemon-*`,
#      `tmux-*`, `firstmate-herdr-*`) are kept (`daemon-protected`).
#   4. Protected roots (`~/.treehouse`, `~/firstmate/data`, `$FM_HOME/data`,
#      `$FM_HOME/state`, `/Volumes`) are kept (`protected-root`).
#   5. Operational markdown/record names (`owner-answer*`, `captain-*`,
#      `decision*`, `standing*`) at top level or anywhere inside a candidate are
#      kept (`operational-record`).
#   6. Directories containing `.git` or `.fm-slot-owner` are kept (`git-or-slot`).
#   7. Live WAL SQLite databases (`*.db`, `*.db-wal`, `*.db-shm`, `*.db-journal`,
#      `*.sqlite*`, `judgment-cache.db*`) at top level or inside a candidate are
#      kept (`sqlite-db`).
#   8. Active `state/*.meta` records protect active worktrees, tasktmp dirs,
#      Claude project slugs, and Claude session IDs, and `state/*.omp-session.json`
#      records protect their `task_session_file` and `current_session_file`
#      (`active-meta`). Records load from every local Firstmate home on this
#      machine: the local root home reached through `.fm-secondmate-parent`
#      bindings and every local secondmate registered below it
#      (fm_local_firstmate_state_dirs in bin/fm-wake-lib.sh). An unset `FM_HOME`
#      whose default home (this script's checkout) is a linked git worktree, a
#      missing `$FM_HOME/state`, a secondmate home without a parent binding, an
#      unresolvable home tree, an unreadable `.meta`, or an unparseable
#      `.omp-session.json` refuses the whole run with exit 2.
#   9. Deep mtime age floor: nothing at or under the candidate may have an mtime
#      newer than the bucket age floor; a failed find keeps it (`young-or-unreadable`).
#  10. Exact-path-boundary `ps` check (not substring match, so a shorter sibling
#      prefix never false-matches a longer sibling); a failed or empty ps snapshot
#      keeps remaining candidates (`ps-failed`) and exits 3.
#  11. Open-handle `lsof` check (exact path boundary against realpath and
#      `/private`-stripped alias); a failed or empty lsof snapshot keeps remaining
#      candidates (`lsof-failed`) and exits 3.
#      In `--apply` mode, both `ps` and `lsof` are re-verified immediately before
#      removing each eligible entry. Honest limit (matching bin/fm-scratch-reaper.sh):
#      a process opening an aged (>=6h-168h untouched) entry in the microsecond
#      window between the pre-remove `lsof` check and `rm -rf` cannot be observed
#      by userspace snapshot checks.
#  12. For `omp-sessions`, `<stem>.jsonl`, its sibling `<stem>/` directory, and
#      its hidden `.<stem>.jsonl.*` lock files (`.lock.os`, `.owner.lock`) inside
#      each `<project>/` folder are evaluated as one atomic session group: if any
#      part is young, active, or protected, every part is kept.
#  13. For `uv-cache`, the reaper is advisory-only (operator-approved 2026-11-29):
#      it reports cache size and recommends running `uv cache prune` manually
#      when idle, never deleting files inside `~/.cache/uv` automatically.
#
# Environment seams (for tests and alternate roots):
#   FM_HOME, FM_STATE_OVERRIDE, FM_DATA_OVERRIDE
#   FM_TIER1_TMPDIR, FM_TIER1_CLAUDE_DIR, FM_TIER1_OMP_DIR, FM_TIER1_GRAFT_CACHE,
#   FM_TIER1_UV_CACHE, FM_TIER1_GO_CACHE, FM_TIER1_UID
#   FM_TIER1_PS_CMD, FM_TIER1_LSOF_CMD
#
# Exit status:
#   0  Completed cleanly (all candidates decided).
#   2  Invalid arguments, or active task records cannot be loaded (see invariant 8).
#   3  Process (`ps`) or open-handle (`lsof`) inspection failed; nothing unsafe removed.
#
# Regression coverage: tests/fm-tier1-reap.test.sh.
set -u

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }

SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
FM_HOME_EFF=${FM_HOME:-$(CDPATH='' cd -P -- "$SCRIPT_DIR/.." && pwd -P)}
STATE_DIR=${FM_STATE_OVERRIDE:-$FM_HOME_EFF/state}
DATA_DIR=${FM_DATA_OVERRIDE:-$FM_HOME_EFF/data}

APPLY=0
MIN_AGE_OVERRIDE=
SESSION_AGE_HOURS=168
SELECTED_BUCKETS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --min-age-hours)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      MIN_AGE_OVERRIDE=$2
      shift
      ;;
    --session-age-hours)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      SESSION_AGE_HOURS=$2
      shift
      ;;
    --bucket)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      SELECTED_BUCKETS+=("$2")
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fm-tier1-reap: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ -n "$MIN_AGE_OVERRIDE" ]; then
  case "$MIN_AGE_OVERRIDE" in
    ''|*[!0-9]*|0*|???????*) echo "fm-tier1-reap: --min-age-hours requires an integer >= 6 with no leading zero and at most 6 digits" >&2; exit 2 ;;
  esac
  if [ "$MIN_AGE_OVERRIDE" -lt 6 ]; then
    echo "fm-tier1-reap: --min-age-hours must be >= 6 (got $MIN_AGE_OVERRIDE)" >&2
    exit 2
  fi
fi

case "$SESSION_AGE_HOURS" in
  ''|*[!0-9]*|0*|???????*) echo "fm-tier1-reap: --session-age-hours requires an integer >= 24 with no leading zero and at most 6 digits" >&2; exit 2 ;;
esac
if [ "$SESSION_AGE_HOURS" -lt 24 ]; then
  echo "fm-tier1-reap: --session-age-hours must be >= 24 (got $SESSION_AGE_HOURS)" >&2
  exit 2
fi

ALL_BUCKETS=(claude-tmp claude-jobs claude-telemetry omp-sessions graft-projects uv-cache go-build-cache state-hygiene)
if [ "${#SELECTED_BUCKETS[@]}" -gt 0 ]; then
  for b in "${SELECTED_BUCKETS[@]}"; do
    valid=0
    for known in "${ALL_BUCKETS[@]}"; do
      [ "$b" != "$known" ] || { valid=1; break; }
    done
    if [ "$valid" -ne 1 ]; then
      echo "fm-tier1-reap: unknown bucket: $b" >&2
      exit 2
    fi
  done
  BUCKETS=("${SELECTED_BUCKETS[@]}")
else
  BUCKETS=("${ALL_BUCKETS[@]}")
fi

refuse_records() { # <reason>
  echo "fm-tier1-reap: $1; refusing so active tasks stay protected (run from a Firstmate home or set FM_HOME)" >&2
  exit 2
}

if [ -z "${FM_HOME:-}" ] && [ -e "$FM_HOME_EFF/.git" ] && [ ! -d "$FM_HOME_EFF/.git" ]; then
  refuse_records "FM_HOME is unset and the default home $FM_HOME_EFF is a linked git worktree, not a Firstmate home"
fi
[ -d "$STATE_DIR" ] || refuse_records "state dir $STATE_DIR does not exist"
if [ -e "$FM_HOME_EFF/.fm-secondmate-home" ] \
    && ! { [ -e "$FM_HOME_EFF/.fm-secondmate-parent" ] || [ -L "$FM_HOME_EFF/.fm-secondmate-parent" ]; }; then
  refuse_records "secondmate home $FM_HOME_EFF has no .fm-secondmate-parent binding to its parent home"
fi
FM_HOME=$FM_HOME_EFF
STATE=$STATE_DIR
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

canon_dir() { # <dir>
  (CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P)
}

canon_path() { # <path>
  local p=$1 parent base
  if [ -d "$p" ] && [ ! -L "$p" ]; then
    canon_dir "$p"
    return $?
  fi
  parent=${p%/*}
  base=${p##*/}
  [ -n "$parent" ] || parent=/
  parent=$(canon_dir "$parent") || return 1
  if [ "$parent" = / ]; then
    printf '/%s\n' "$base"
  else
    printf '%s/%s\n' "$parent" "$base"
  fi
}

# Protected roots (canonical where they exist, plus literal fallbacks).
PROTECTED_ROOTS=()
add_protected_root() {
  local raw=$1 c
  [ -n "$raw" ] || return 0
  PROTECTED_ROOTS+=("${raw%/}")
  if c=$(canon_dir "$raw" 2>/dev/null); then
    [ "$c" = "${raw%/}" ] || PROTECTED_ROOTS+=("${c%/}")
  fi
}
add_protected_root "$HOME/.treehouse"
add_protected_root "$HOME/firstmate/data"
add_protected_root "$DATA_DIR"
add_protected_root "$STATE_DIR"
add_protected_root "/Volumes"

is_under_protected_root() { # <path>
  local p=${1%/} root
  for root in "${PROTECTED_ROOTS[@]}"; do
    [ -n "$root" ] || continue
    case "$p" in
      "$root"|"$root"/*) return 0 ;;
    esac
    case "$root" in
      "$p"|"$p"/*) return 0 ;;
    esac
  done
  return 1
}

# Collect active task records from every local Firstmate home on this machine.
ACTIVE_PATHS=()
ACTIVE_SLUGS=()
ACTIVE_SESSIONS=()

claude_slug() { # <path>
  printf '%s' "$1" | tr -c 'A-Za-z0-9' '-'
}

collect_meta_dir() { # <state-dir>
  local sdir=$1 meta rec key val cval vals
  for meta in "$sdir"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    [ -r "$meta" ] || refuse_records "cannot read active task record $meta"
    while IFS='=' read -r key val; do
      [ -n "$val" ] || continue
      case "$key" in
        worktree)
          ACTIVE_PATHS+=("${val%/}")
          ACTIVE_SLUGS+=("$(claude_slug "$val")")
          if cval=$(canon_dir "$val" 2>/dev/null); then
            ACTIVE_PATHS+=("${cval%/}")
            ACTIVE_SLUGS+=("$(claude_slug "$cval")")
          fi
          ;;
        tasktmp)
          ACTIVE_PATHS+=("${val%/}")
          if cval=$(canon_dir "$val" 2>/dev/null); then
            ACTIVE_PATHS+=("${cval%/}")
          fi
          ;;
        claude_session_id)
          ACTIVE_SESSIONS+=("$val")
          ;;
      esac
    done < "$meta"
  done
  for rec in "$sdir"/*.omp-session.json; do
    [ -f "$rec" ] && [ ! -L "$rec" ] || continue
    vals=$(jq -r '.task_session_file, .current_session_file | strings' "$rec" 2>/dev/null) \
      || refuse_records "cannot parse OMP session record $rec"
    while IFS= read -r val; do
      [ -n "$val" ] || continue
      ACTIVE_PATHS+=("${val%/}")
      if cval=$(canon_path "$val" 2>/dev/null); then
        ACTIVE_PATHS+=("${cval%/}")
      fi
    done <<< "$vals"
  done
}

fm_local_firstmate_state_dirs "$STATE_DIR" \
  || refuse_records "cannot resolve every local Firstmate home: $FM_LOCAL_FIRSTMATE_ERROR"
for sdir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
  collect_meta_dir "$sdir"
done

is_active_meta() { # <bucket> <entry-path> <entry-name>
  local bucket=$1 entry=$2 name=$3 p s
  for p in ${ACTIVE_PATHS[@]+"${ACTIVE_PATHS[@]}"}; do
    [ -n "$p" ] || continue
    case "$entry" in
      "$p"|"$p"/*) return 0 ;;
    esac
    case "$p" in
      "$entry"/*) return 0 ;;
    esac
  done
  if [ "$bucket" = claude-tmp ]; then
    for s in ${ACTIVE_SLUGS[@]+"${ACTIVE_SLUGS[@]}"}; do
      [ -n "$s" ] && [ "$name" = "$s" ] && return 0
    done
  fi
  for s in ${ACTIVE_SESSIONS[@]+"${ACTIVE_SESSIONS[@]}"}; do
    [ -n "$s" ] || continue
    case "$name" in
      *"$s"*) return 0 ;;
    esac
  done
  return 1
}

has_control_chars() { # <name>
  local cleaned
  cleaned=$(printf '%s' "$1" | tr -d '[:cntrl:]')
  [ "$cleaned" != "$1" ]
}

is_daemon_protected_name() { # <name>
  case "$1" in
    com.apple.*|cc-socks|cc-daemon-*|tmux-*|firstmate-herdr-*) return 0 ;;
  esac
  return 1
}

is_operational_record_name() { # <name>
  case "$1" in
    owner-answer*|captain-*|decision*|standing*) return 0 ;;
  esac
  return 1
}

is_sqlite_name() { # <name>
  case "$1" in
    *.db|*.db-wal|*.db-shm|*.db-journal|*.sqlite*|judgment-cache.db*) return 0 ;;
  esac
  return 1
}

# Lazy snapshots for ps and lsof, with forced refresh before deletion.
PS_LOADED=0
PS_OK=0
PS_SNAPSHOT=
LSOF_LOADED=0
LSOF_OK=0
LSOF_SNAPSHOT=
INSPECT_FAILED=0

refresh_ps_snapshot() {
  PS_LOADED=1
  local rc=0
  if [ -n "${FM_TIER1_PS_CMD:-}" ]; then
    PS_SNAPSHOT=$(eval "$FM_TIER1_PS_CMD" 2>/dev/null) || rc=$?
  else
    PS_SNAPSHOT=$(LC_ALL=C ps -ax -o args= 2>/dev/null) || rc=$?
  fi
  if [ "$rc" -eq 0 ] && [ -n "$PS_SNAPSHOT" ]; then
    PS_OK=1
  else
    PS_OK=0
    INSPECT_FAILED=1
  fi
}

ensure_ps_snapshot() {
  [ "$PS_LOADED" -eq 0 ] || return 0
  refresh_ps_snapshot
}

# Exact-path-boundary match against PS_SNAPSHOT (NOT substring match):
# needle P matches only when preceded by start-of-line or delimiter
# (space, tab, =, :, ', ", ,) and followed by end-of-line or delimiter
# (space, tab, /, ', ", :, ,).
ps_matches_path_exact() { # <path>
  local needle=$1 alias_path=
  case "$needle" in
    /private/tmp/*|/private/var/*) alias_path=${needle#/private} ;;
  esac
  FM_NEEDLE="$needle" FM_ALIAS="$alias_path" awk '
    function match_boundary(line, needle,    pos, start, nlen, llen, before, after, rest) {
      if (needle == "") return 0
      nlen = length(needle)
      llen = length(line)
      start = 1
      while (start <= llen) {
        rest = substr(line, start)
        pos = index(rest, needle)
        if (pos == 0) return 0
        pos = start + pos - 1
        before = (pos == 1) ? "" : substr(line, pos - 1, 1)
        after  = (pos + nlen > llen) ? "" : substr(line, pos + nlen, 1)
        if ((before == "" || before ~ /[ \t=:\x27",]/) && (after == "" || after ~ /[ \t\/\x27":,]/)) {
          return 1
        }
        start = pos + 1
      }
      return 0
    }
    BEGIN { n = ENVIRON["FM_NEEDLE"]; a = ENVIRON["FM_ALIAS"]; hit = 0 }
    {
      if (match_boundary($0, n) || (a != "" && match_boundary($0, a))) {
        hit = 1
        exit 0
      }
    }
    END { exit(hit ? 0 : 1) }
  ' <<< "$PS_SNAPSHOT"
}

refresh_lsof_snapshot() {
  LSOF_LOADED=1
  local rc=0
  if [ -n "${FM_TIER1_LSOF_CMD:-}" ]; then
    LSOF_SNAPSHOT=$(eval "$FM_TIER1_LSOF_CMD" 2>/dev/null) || rc=$?
  else
    if ! command -v lsof >/dev/null 2>&1; then
      LSOF_OK=0
      INSPECT_FAILED=1
      return 0
    fi
    LSOF_SNAPSHOT=$(lsof -n -P -w -F n 2>/dev/null) || rc=$?
  fi
  if [ "$rc" -eq 0 ] && [ -n "$LSOF_SNAPSHOT" ]; then
    LSOF_OK=1
  else
    LSOF_OK=0
    INSPECT_FAILED=1
  fi
}

ensure_lsof_snapshot() {
  [ "$LSOF_LOADED" -eq 0 ] || return 0
  refresh_lsof_snapshot
}

lsof_matches_path_exact() { # <path>
  local needle=$1 alias_path=
  case "$needle" in
    /private/tmp/*|/private/var/*) alias_path=${needle#/private} ;;
  esac
  FM_NEEDLE="n$needle" FM_ALIAS="${alias_path:+n$alias_path}" awk '
    BEGIN {
      n = ENVIRON["FM_NEEDLE"]; n_slash = n "/"
      a = ENVIRON["FM_ALIAS"];  a_slash = (a != "" ? a "/" : "")
      nlen = length(n_slash); alen = length(a_slash)
      hit = 0
    }
    {
      if ($0 == n || substr($0, 1, nlen) == n_slash) { hit = 1; exit 0 }
      if (a != "" && ($0 == a || substr($0, 1, alen) == a_slash)) { hit = 1; exit 0 }
    }
    END { exit(hit ? 0 : 1) }
  ' <<< "$LSOF_SNAPSHOT"
}

# Evaluate whether <entry> passes every safety check for <bucket> and <age_hours>.
# Sets CANDIDATE_REASON on keep (returns 1) or leaves it empty when eligible (returns 0).
CANDIDATE_REASON=
CANDIDATE_CANON=
check_candidate_eligible() { # <bucket> <entry> <age-hours>
  local bucket=$1 entry=$2 age_hours=$3 name canon hit fresh
  CANDIDATE_REASON=
  CANDIDATE_CANON=
  name=${entry##*/}
  if has_control_chars "$name"; then
    CANDIDATE_REASON=control-character-name; return 1
  fi
  if [ -L "$entry" ] || [ -S "$entry" ] || [ -p "$entry" ]; then
    CANDIDATE_REASON=special-file; return 1
  fi
  if is_daemon_protected_name "$name"; then
    CANDIDATE_REASON=daemon-protected; return 1
  fi
  if ! canon=$(canon_path "$entry"); then
    CANDIDATE_REASON=unresolvable; return 1
  fi
  CANDIDATE_CANON=$canon
  if is_under_protected_root "$canon" || is_under_protected_root "$entry"; then
    CANDIDATE_REASON=protected-root; return 1
  fi
  if is_operational_record_name "$name"; then
    CANDIDATE_REASON=operational-record; return 1
  fi
  if is_sqlite_name "$name"; then
    CANDIDATE_REASON=sqlite-db; return 1
  fi
  if [ -d "$entry" ]; then
    if ! hit=$(find "$entry" \( -name 'owner-answer*' -o -name 'captain-*' -o -name 'decision*' -o -name 'standing*' \) -print -quit 2>/dev/null) || [ -n "$hit" ]; then
      CANDIDATE_REASON=operational-record; return 1
    fi
    if ! hit=$(find "$entry" \( -name 'com.apple.*' -o -name 'cc-socks' -o -name 'cc-daemon-*' -o -name 'tmux-*' -o -name 'firstmate-herdr-*' \) -print -quit 2>/dev/null) || [ -n "$hit" ]; then
      CANDIDATE_REASON=daemon-protected; return 1
    fi
    if ! hit=$(find "$entry" \( -name '.git' -o -name '.fm-slot-owner' \) -print -quit 2>/dev/null) || [ -n "$hit" ]; then
      CANDIDATE_REASON=git-or-slot; return 1
    fi
    if ! hit=$(find "$entry" \( -type s -o -type p -o -type l \) -print -quit 2>/dev/null) || [ -n "$hit" ]; then
      CANDIDATE_REASON=contains-special-file; return 1
    fi
    if ! hit=$(find "$entry" \( -name '*.db' -o -name '*.db-wal' -o -name '*.db-shm' -o -name '*.db-journal' -o -name '*.sqlite*' -o -name 'judgment-cache.db*' \) -print -quit 2>/dev/null) || [ -n "$hit" ]; then
      CANDIDATE_REASON=sqlite-db; return 1
    fi
  fi
  if is_active_meta "$bucket" "$canon" "$name"; then
    CANDIDATE_REASON=active-meta; return 1
  fi
  # Add 1 minute to the floor so macOS find -mmin's upward minute rounding
  # never admits a file aged just under the requested hour boundary.
  if ! fresh=$(find "$entry" -mmin -"$((age_hours * 60 + 1))" -print -quit 2>/dev/null) || [ -n "$fresh" ]; then
    CANDIDATE_REASON=young-or-unreadable; return 1
  fi
  ensure_ps_snapshot
  if [ "$PS_OK" -ne 1 ]; then
    CANDIDATE_REASON=ps-failed; return 1
  fi
  if ps_matches_path_exact "$canon"; then
    CANDIDATE_REASON=active-ps; return 1
  fi
  ensure_lsof_snapshot
  if [ "$LSOF_OK" -ne 1 ]; then
    CANDIDATE_REASON=lsof-failed; return 1
  fi
  if lsof_matches_path_exact "$canon"; then
    CANDIDATE_REASON='open-handle'; return 1
  fi
  return 0
}

# Re-verify ps, lsof, and a final post-lsof ps immediately before deleting
# <canon> so a process that opens a handle before lsof OR starts during lsof
# naming <canon> in its arguments is detected.
recheck_live_before_remove() { # <canon>
  CANDIDATE_REASON=
  refresh_ps_snapshot
  if [ "$PS_OK" -ne 1 ]; then
    CANDIDATE_REASON=ps-failed; return 1
  fi
  if ps_matches_path_exact "$1"; then
    CANDIDATE_REASON=active-ps; return 1
  fi
  refresh_lsof_snapshot
  if [ "$LSOF_OK" -ne 1 ]; then
    CANDIDATE_REASON=lsof-failed; return 1
  fi
  if lsof_matches_path_exact "$1"; then
    CANDIDATE_REASON='open-handle'; return 1
  fi
  refresh_ps_snapshot
  if [ "$PS_OK" -ne 1 ]; then
    CANDIDATE_REASON=ps-failed; return 1
  fi
  if ps_matches_path_exact "$1"; then
    CANDIDATE_REASON=active-ps; return 1
  fi
  return 0
}

process_candidate() { # <bucket> <entry> <age-hours>
  local bucket=$1 entry=$2 age_hours=$3 canon
  if ! check_candidate_eligible "$bucket" "$entry" "$age_hours"; then
    if [ "$CANDIDATE_REASON" = control-character-name ]; then
      printf 'kept %s %s reason=%s\n' "$bucket" "$(printf '%s' "$entry" | tr '[:cntrl:]' '?')" "$CANDIDATE_REASON"
    else
      printf 'kept %s %s reason=%s\n' "$bucket" "$entry" "$CANDIDATE_REASON"
    fi
    return 0
  fi
  canon=$CANDIDATE_CANON
  if [ "$APPLY" -eq 1 ]; then
    if ! recheck_live_before_remove "$canon"; then
      printf 'kept %s %s reason=%s\n' "$bucket" "$entry" "$CANDIDATE_REASON"
      return 0
    fi
    if [ -L "$entry" ] || [ ! -e "$entry" ]; then
      printf 'kept %s %s reason=changed-before-remove\n' "$bucket" "$entry"
      return 0
    fi
    if rm -rf -- "$entry"; then
      printf 'removed %s %s age>=%sh\n' "$bucket" "$entry" "$age_hours"
    else
      printf 'kept %s %s reason=remove-failed\n' "$bucket" "$entry"
    fi
  else
    printf 'would-remove %s %s age>=%sh\n' "$bucket" "$entry" "$age_hours"
  fi
}

# Evaluate a group of sibling OMP session paths (e.g. <stem>.jsonl + <stem>/)
# atomically: if any member fails any check, every member in the group is kept.
process_candidate_group() { # <bucket> <age-hours> <entry>...
  local bucket=$1 age_hours=$2
  shift 2
  local members=("$@") canons=() m reason=
  for m in "${members[@]}"; do
    if ! check_candidate_eligible "$bucket" "$m" "$age_hours"; then
      reason=$CANDIDATE_REASON
      break
    fi
    canons+=("$CANDIDATE_CANON")
  done
  if [ -n "$reason" ]; then
    for m in "${members[@]}"; do
      printf 'kept %s %s reason=%s\n' "$bucket" "$m" "$reason"
    done
    return 0
  fi
  if [ "$APPLY" -eq 1 ]; then
    # Take one shared ps snapshot, one shared lsof snapshot, and one final
    # post-lsof ps snapshot for the whole group, matching every member against
    # each snapshot so both late-opening handles and processes starting during
    # lsof protect every companion path atomically.
    local c
    refresh_ps_snapshot
    if [ "$PS_OK" -ne 1 ]; then
      reason=ps-failed
    else
      for c in "${canons[@]}"; do
        if ps_matches_path_exact "$c"; then
          reason=active-ps
          break
        fi
      done
    fi
    if [ -z "$reason" ]; then
      refresh_lsof_snapshot
      if [ "$LSOF_OK" -ne 1 ]; then
        reason=lsof-failed
      else
        for c in "${canons[@]}"; do
          if lsof_matches_path_exact "$c"; then
            reason='open-handle'
            break
          fi
        done
      fi
    fi
    if [ -z "$reason" ]; then
      refresh_ps_snapshot
      if [ "$PS_OK" -ne 1 ]; then
        reason=ps-failed
      else
        for c in "${canons[@]}"; do
          if ps_matches_path_exact "$c"; then
            reason=active-ps
            break
          fi
        done
      fi
    fi
    if [ -n "$reason" ]; then
      for m in "${members[@]}"; do
        printf 'kept %s %s reason=%s\n' "$bucket" "$m" "$reason"
      done
      return 0
    fi
    for m in "${members[@]}"; do
      if [ -L "$m" ] || [ ! -e "$m" ]; then
        printf 'kept %s %s reason=changed-before-remove\n' "$bucket" "$m"
        continue
      fi
      if rm -rf -- "$m"; then
        printf 'removed %s %s age>=%sh\n' "$bucket" "$m" "$age_hours"
      else
        printf 'kept %s %s reason=remove-failed\n' "$bucket" "$m"
      fi
    done
  else
    for m in "${members[@]}"; do
      printf 'would-remove %s %s age>=%sh\n' "$bucket" "$m" "$age_hours"
    done
  fi
}

UID_EFF=${FM_TIER1_UID:-$(id -u)}
TMPDIR_EFF=${FM_TIER1_TMPDIR:-/private/tmp}
CLAUDE_DIR_EFF=${FM_TIER1_CLAUDE_DIR:-$HOME/.claude}
OMP_DIR_EFF=${FM_TIER1_OMP_DIR:-$HOME/.omp}
GRAFT_CACHE_EFF=${FM_TIER1_GRAFT_CACHE:-$HOME/.cache/graft}
UV_CACHE_EFF=${FM_TIER1_UV_CACHE:-$HOME/.cache/uv}
GO_CACHE_EFF=${FM_TIER1_GO_CACHE:-$HOME/Library/Caches/go-build}

STATE_HYGIENE_KIND=

state_hygiene_min_age_secs() {
  if [ -n "${MIN_AGE_OVERRIDE:-}" ]; then
    printf '%s' $((MIN_AGE_OVERRIDE * 3600))
  else
    printf '1800'
  fi
}

state_hygiene_mtime() { # <path>
  if [ "$(uname 2>/dev/null)" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

state_hygiene_pid_dead() { # <pid>
  local pid=$1 st err ps_hit proc_root=${FM_PROC_ROOT_OVERRIDE:-}
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$pid" -gt 1 ] || return 1
  if [ -n "$proc_root" ]; then
    fm_pid_alive "$pid" && return 1 || return 0
  fi
  if LC_ALL=C kill -0 "$pid" 2>/dev/null; then
    st=$(LC_ALL=C ps -o stat= -p "$pid" 2>/dev/null) || return 1
    st=${st#"${st%%[![:space:]]*}"}
    case "$st" in
      Z*) return 0 ;;
      *) return 1 ;;
    esac
  fi
  err=$(LC_ALL=C kill -0 "$pid" 2>&1 || true)
  case "$err" in
    *[Nn]o\ such\ process*|*[Nn]o\ such*) ;;
    *) return 1 ;;
  esac
  ps_hit=$(LC_ALL=C ps -p "$pid" -o pid= 2>/dev/null || true)
  ps_hit=${ps_hit//[[:space:]]/}
  [ -z "$ps_hit" ]
}

HYGIENE_LINK_RAW=
HYGIENE_LINK_CANON=
state_hygiene_resolve_link_target() { # <symlink-path>
  local lp=$1 raw
  HYGIENE_LINK_RAW=
  HYGIENE_LINK_CANON=
  [ -L "$lp" ] || return 1
  raw=$(readlink "$lp" 2>/dev/null) || return 1
  [ -n "$raw" ] || return 1
  case "$raw" in
    /*) ;;
    *) raw="${lp%/*}/$raw" ;;
  esac
  HYGIENE_LINK_RAW=${raw%/}
  HYGIENE_LINK_CANON=$(canon_path "$HYGIENE_LINK_RAW" 2>/dev/null || true)
  HYGIENE_LINK_CANON=${HYGIENE_LINK_CANON%/}
  return 0
}

state_hygiene_lock_owner_safe() { # <sdir> <entry>
  local sdir=$1 entry=$2 base=${2##*/} reaper lock_base lock_name lock_path owner_pid child cname old_canon
  [ -d "$entry" ] && [ ! -L "$entry" ] || { CANDIDATE_REASON=not-a-directory; return 1; }
  [ -r "$entry" ] && [ -x "$entry" ] || { CANDIDATE_REASON=unreadable-owner-dir; return 1; }
  lock_base=$base
  reaper=${base##*.reaped.}
  case "$reaper" in
    "$base"|''|*[!0-9]*) ;;
    *)
      if ! state_hygiene_pid_dead "$reaper"; then
        CANDIDATE_REASON=live-reaper-pid
        return 1
      fi
      lock_base=${base%.reaped.*}
      ;;
  esac
  case "$lock_base" in
    *.lock.steal.owner.*|*.lock.owner.*)
      lock_name=${lock_base%.owner.*}
      ;;
    *)
      CANDIDATE_REASON=non-hygiene-entry
      return 1
      ;;
  esac
  lock_path="$sdir/$lock_name"
  if [ -L "$lock_path" ]; then
    if ! state_hygiene_resolve_link_target "$lock_path"; then
      CANDIDATE_REASON=active-lock-unreadable
      return 1
    fi
    old_canon=$(canon_path "$sdir/$lock_base" 2>/dev/null || true)
    old_canon=${old_canon%/}
    if [ "$HYGIENE_LINK_RAW" = "${entry%/}" ] \
      || { [ -n "$HYGIENE_LINK_CANON" ] && [ "$HYGIENE_LINK_CANON" = "${CANDIDATE_CANON%/}" ]; } \
      || [ "$HYGIENE_LINK_RAW" = "${sdir%/}/$lock_base" ] \
      || { [ -n "$old_canon" ] && [ "$HYGIENE_LINK_CANON" = "$old_canon" ]; }; then
      CANDIDATE_REASON=active-lock
      return 1
    fi
  fi
  if [ ! -f "$entry/pid" ] || [ -L "$entry/pid" ] || [ ! -r "$entry/pid" ]; then
    CANDIDATE_REASON=live-or-unreadable-pid
    return 1
  fi
  IFS= read -r owner_pid < "$entry/pid" 2>/dev/null || owner_pid=
  owner_pid=${owner_pid%$'\r'}
  if ! state_hygiene_pid_dead "$owner_pid"; then
    CANDIDATE_REASON=live-or-unreadable-pid
    return 1
  fi
  for child in "$entry"/* "$entry"/.[!.]* "$entry"/..?*; do
    { [ -e "$child" ] || [ -L "$child" ]; } || continue
    cname=${child##*/}
    if has_control_chars "$cname"; then
      CANDIDATE_REASON=control-character-name
      return 1
    fi
    if [ -L "$child" ]; then
      case "$cname" in
        *.lock.owner.*|*.lock.steal.owner.*) ;;
        *) CANDIDATE_REASON=contains-special-file; return 1 ;;
      esac
    elif [ -d "$child" ] || [ -S "$child" ] || [ -p "$child" ]; then
      CANDIDATE_REASON=contains-special-file
      return 1
    elif [ -f "$child" ]; then
      case "$cname" in
        pid|pid-identity|monitor-record|fm-home|role|watcher-path|reaper-[0-9]*-identity) ;;
        *) CANDIDATE_REASON=unexpected-child; return 1 ;;
      esac
    else
      CANDIDATE_REASON=contains-special-file
      return 1
    fi
  done
  return 0
}

state_hygiene_producer_lock_active() { # <sdir>
  local sdir=$1 lp pid m now min_age
  now=$(date +%s)
  min_age=$(state_hygiene_min_age_secs)
  for lp in "$sdir/.home-summary-refresh.lock" "$sdir/.home-summary-refresh.lock.steal"; do
    if [ -e "$lp" ] || [ -L "$lp" ]; then
      return 0
    fi
  done
  for lp in "$sdir"/.home-summary-refresh.lock*.reaped.*; do
    if [ -e "$lp" ] || [ -L "$lp" ]; then
      pid=${lp##*.reaped.}
      state_hygiene_pid_dead "$pid" || return 0
      m=$(state_hygiene_mtime "$lp" || true)
      case "$m" in ''|*[!0-9]*) return 0 ;; esac
      [ "$m" -le "$now" ] && [ $((now - m)) -ge "$min_age" ] || return 0
    fi
  done
  return 1
}

STATE_HYGIENE_LOCK_SDIR=
# shellcheck disable=SC2329
state_hygiene_cleanup() {
  trap '' HUP INT TERM
  [ -z "$STATE_HYGIENE_LOCK_SDIR" ] || state_hygiene_release_producer_lock "$STATE_HYGIENE_LOCK_SDIR"
}
trap state_hygiene_cleanup EXIT
trap - HUP TERM
trap 'exit 130' INT

state_hygiene_acquire_producer_lock() { # <sdir>
  STATE_HYGIENE_LOCK_SDIR=$1
  fm_lock_try_create "$1/.home-summary-refresh.lock" || { STATE_HYGIENE_LOCK_SDIR=; return 1; }
}

state_hygiene_release_producer_lock() { # <sdir>
  fm_lock_release "$1/.home-summary-refresh.lock" || true
  if [ ! -e "$1/.home-summary-refresh.pending" ]; then
    STATE_HYGIENE_LOCK_SDIR=
    return 0
  fi
  if [ "$1" = "$STATE_DIR" ]; then
    (trap - HUP INT TERM; FM_HOME="$FM_HOME_EFF" exec "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach) >/dev/null 2>&1 || true
  else
    (trap - HUP INT TERM; exec env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
      FM_HOME="${1%/*}" "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach) >/dev/null 2>&1 || true
  fi
  STATE_HYGIENE_LOCK_SDIR=
}

state_hygiene_check_candidate() { # <sdir> <entry> <min-age-secs>
  local sdir=$1 entry=$2 min_age=$3 name canon now m child cm
  CANDIDATE_REASON=
  CANDIDATE_CANON=
  STATE_HYGIENE_KIND=
  name=${entry##*/}
  if has_control_chars "$name"; then
    CANDIDATE_REASON=control-character-name
    return 1
  fi
  if [ -L "$entry" ] || [ -S "$entry" ] || [ -p "$entry" ]; then
    CANDIDATE_REASON=special-file
    return 1
  fi
  if ! canon=$(canon_path "$entry"); then
    CANDIDATE_REASON=unresolvable
    return 1
  fi
  CANDIDATE_CANON=$canon
  case "$name" in
    *.lock.steal.owner.*|*.lock.owner.*)
      STATE_HYGIENE_KIND='lock-owner'
      state_hygiene_lock_owner_safe "$sdir" "$entry" || return 1
      ;;
    .home-summary.json.?*|.home-summary-error.?*|.home-input.json.?*)
      if [[ "$name" == .home-input.* && "$entry" != "$sdir/.home-summary-stage/"* ]]; then
        CANDIDATE_REASON=non-hygiene-entry
        return 1
      fi
      if [ ! -f "$entry" ] || [ -d "$entry" ]; then
        CANDIDATE_REASON=not-a-regular-file
        return 1
      fi
      STATE_HYGIENE_KIND='summary-temp'
      if state_hygiene_producer_lock_active "$sdir"; then
        CANDIDATE_REASON=active-producer-lock
        return 1
      fi
      ;;
    *)
      CANDIDATE_REASON=non-hygiene-entry
      return 1
      ;;
  esac
  now=$(date +%s) || { CANDIDATE_REASON=young-or-unreadable; return 1; }
  m=$(state_hygiene_mtime "$entry") || { CANDIDATE_REASON=young-or-unreadable; return 1; }
  case "$m" in ''|*[!0-9]*) CANDIDATE_REASON=young-or-unreadable; return 1 ;; esac
  if [ "$m" -gt "$now" ] || [ $((now - m)) -lt "$min_age" ]; then
    CANDIDATE_REASON=young-or-unreadable
    return 1
  fi
  if [ -d "$entry" ]; then
    for child in "$entry"/* "$entry"/.[!.]* "$entry"/..?*; do
      { [ -e "$child" ] || [ -L "$child" ]; } || continue
      cm=$(state_hygiene_mtime "$child") || { CANDIDATE_REASON=young-or-unreadable; return 1; }
      case "$cm" in ''|*[!0-9]*) CANDIDATE_REASON=young-or-unreadable; return 1 ;; esac
      if [ "$cm" -gt "$now" ] || [ $((now - cm)) -lt "$min_age" ]; then
        CANDIDATE_REASON=young-or-unreadable
        return 1
      fi
    done
  fi
  ensure_ps_snapshot
  if [ "$PS_OK" -ne 1 ]; then
    CANDIDATE_REASON=ps-failed
    return 1
  fi
  if ps_matches_path_exact "$canon"; then
    CANDIDATE_REASON=active-ps
    return 1
  fi
  ensure_lsof_snapshot
  if [ "$LSOF_OK" -ne 1 ]; then
    CANDIDATE_REASON=lsof-failed
    return 1
  fi
  if lsof_matches_path_exact "$canon"; then
    CANDIDATE_REASON='open-handle'
    return 1
  fi
  return 0
}

state_hygiene_remove_entry() { # <sdir> <entry> <canon> <kind> <min-age-secs>
  local sdir=$1 entry=$2 canon=$3 kind=$4 min_age=$5 lock_held=0 child
  CANDIDATE_CANON=$canon
  if [ "$APPLY" -eq 0 ]; then
    printf 'would-remove state-hygiene %s age>=%ss\n' "$entry" "$min_age"
    return 0
  fi
  if [ "$kind" = summary-temp ]; then
    if ! state_hygiene_acquire_producer_lock "$sdir"; then
      printf 'kept state-hygiene %s reason=active-producer-lock\n' "$entry"
      return 0
    fi
    lock_held=1
  fi
  if ! recheck_live_before_remove "$canon"; then
    [ "$lock_held" -eq 0 ] || state_hygiene_release_producer_lock "$sdir"
    printf 'kept state-hygiene %s reason=%s\n' "$entry" "$CANDIDATE_REASON"
    return 0
  fi
  if [ -L "$entry" ] || { [ ! -e "$entry" ]; }; then
    [ "$lock_held" -eq 0 ] || state_hygiene_release_producer_lock "$sdir"
    printf 'kept state-hygiene %s reason=changed-before-remove\n' "$entry"
    return 0
  fi
  if [ "$kind" = summary-temp ]; then
    if [ -f "$entry" ] && rm -f -- "$entry"; then
      state_hygiene_release_producer_lock "$sdir"
      printf 'removed state-hygiene %s age>=%ss\n' "$entry" "$min_age"
    else
      state_hygiene_release_producer_lock "$sdir"
      printf 'kept state-hygiene %s reason=remove-failed\n' "$entry"
    fi
    return 0
  fi
  if ! state_hygiene_lock_owner_safe "$sdir" "$entry"; then
    printf 'kept state-hygiene %s reason=%s\n' "$entry" "$CANDIDATE_REASON"
    return 0
  fi
  for child in "$entry"/* "$entry"/.[!.]* "$entry"/..?*; do
    { [ -e "$child" ] || [ -L "$child" ]; } || continue
    rm -f -- "$child" 2>/dev/null || true
  done
  if rmdir -- "$entry" 2>/dev/null; then
    printf 'removed state-hygiene %s age>=%ss\n' "$entry" "$min_age"
  else
    printf 'kept state-hygiene %s reason=remove-failed\n' "$entry"
  fi
}

scan_state_hygiene_bucket() {
  local sdir min_age entry seen_list='' bare stage
  min_age=$(state_hygiene_min_age_secs)
  for sdir in ${FM_LOCAL_FIRSTMATE_STATES[@]+"${FM_LOCAL_FIRSTMATE_STATES[@]}"}; do
    bare=$sdir
    while :; do
      case "$bare" in
        ?*/) bare=${bare%/} ;;
        ?*/.) bare=${bare%/.} ;;
        *) break ;;
      esac
    done
    if [ -L "$bare" ]; then
      printf 'kept state-hygiene %s reason=symlinked-state-dir\n' "$sdir"
      continue
    fi
    [ -d "$sdir" ] || continue
    seen_list=$'\n'
    stage="$sdir/.home-summary-stage"
    if [ -L "$stage" ]; then
      printf 'kept state-hygiene %s reason=symlinked-stage-dir\n' "$stage"
      stage=
    elif [ ! -d "$stage" ]; then
      stage=
    fi
    for entry in \
      "$sdir"/*.lock.owner.* "$sdir"/.*.lock.owner.* \
      "$sdir"/*.lock.steal.owner.* "$sdir"/.*.lock.steal.owner.* \
      "$sdir"/.home-summary.json.?* "$sdir"/.home-summary-error.?* \
      ${stage:+"$stage"/.home-summary.json.?* "$stage"/.home-summary-error.?* "$stage"/.home-input.json.?*}; do
      { [ -e "$entry" ] || [ -L "$entry" ]; } || continue
      case "$seen_list" in
        *$'\n'"$entry"$'\n'*) continue ;;
      esac
      seen_list="$seen_list$entry"$'\n'
      if ! state_hygiene_check_candidate "$sdir" "$entry" "$min_age"; then
        if [ "$CANDIDATE_REASON" = control-character-name ]; then
          printf 'kept state-hygiene %s reason=%s\n' "$(printf '%s' "$entry" | tr '[:cntrl:]' '?')" "$CANDIDATE_REASON"
        else
          printf 'kept state-hygiene %s reason=%s\n' "$entry" "$CANDIDATE_REASON"
        fi
        continue
      fi
      state_hygiene_remove_entry "$sdir" "$entry" "$CANDIDATE_CANON" "$STATE_HYGIENE_KIND" "$min_age"
    done
  done
}

scan_bucket() { # <bucket>
  local bucket=$1 root age_hours entry child base size_kb q_root stem sibling members
  if [ "$bucket" = state-hygiene ]; then
    scan_state_hygiene_bucket
    return 0
  fi
  if [ "$bucket" = uv-cache ]; then
    root=$UV_CACHE_EFF
    [ -d "$root" ] && [ ! -L "$root" ] || return 0
    size_kb=$(du -sk "$root" 2>/dev/null | awk '{print $1}')
    [ -n "$size_kb" ] || size_kb=unknown
    printf -v q_root '%q' "$root"
    printf 'advisory uv-cache %s size_kb=%s run: uv cache prune --cache-dir %s (manually when no uv process is active)\n' "$root" "$size_kb" "$q_root"
    return 0
  fi
  case "$bucket" in
    claude-tmp)       root="$TMPDIR_EFF/claude-$UID_EFF"; age_hours=${MIN_AGE_OVERRIDE:-24} ;;
    claude-jobs)      root="$CLAUDE_DIR_EFF/jobs"; age_hours=${MIN_AGE_OVERRIDE:-24} ;;
    claude-telemetry) root="$CLAUDE_DIR_EFF/logs/harness-telemetry"; age_hours=${MIN_AGE_OVERRIDE:-48} ;;
    omp-sessions)     root="$OMP_DIR_EFF/agent/sessions"; age_hours=$SESSION_AGE_HOURS ;;
    graft-projects)   root="$GRAFT_CACHE_EFF/projects"; age_hours=${MIN_AGE_OVERRIDE:-48} ;;
    go-build-cache)   root="$GO_CACHE_EFF"; age_hours=${MIN_AGE_OVERRIDE:-48} ;;
    *) return 0 ;;
  esac
  [ -d "$root" ] && [ ! -L "$root" ] || return 0
  for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
    { [ -e "$entry" ] || [ -L "$entry" ]; } || continue
    base=${entry##*/}
    if [ "$bucket" = omp-sessions ] && [ -d "$entry" ] && [ ! -L "$entry" ]; then
      for child in "$entry"/* "$entry"/.[!.]* "$entry"/..?*; do
        { [ -e "$child" ] || [ -L "$child" ]; } || continue
        stem=${child##*/}
        case "$stem" in
          *.jsonl)
            members=("$child")
            for sibling in "$entry/${stem%.jsonl}" "$entry/.${stem}".*; do
              if [ -e "$sibling" ] || [ -L "$sibling" ]; then
                members+=("$sibling")
              fi
            done
            if [ "${#members[@]}" -gt 1 ]; then
              process_candidate_group "$bucket" "$age_hours" "${members[@]}"
            else
              process_candidate "$bucket" "$child" "$age_hours"
            fi
            ;;
          .*.jsonl.*)
            sibling="$entry/${stem#.}"
            sibling="${sibling%.jsonl.*}.jsonl"
            if [ -e "$sibling" ] || [ -L "$sibling" ]; then
              continue
            fi
            process_candidate "$bucket" "$child" "$age_hours"
            ;;
          *)
            # If this directory/entry has a companion <name>.jsonl, it is
            # evaluated atomically when the .jsonl entry is visited.
            if [ -e "$child.jsonl" ] || [ -L "$child.jsonl" ]; then
              continue
            fi
            process_candidate "$bucket" "$child" "$age_hours"
            ;;
        esac
      done
      continue
    fi
    if [ "$bucket" = go-build-cache ]; then
      case "$base" in
        [0-9a-f][0-9a-f]) ;;
        *) continue ;;
      esac
    fi
    process_candidate "$bucket" "$entry" "$age_hours"
  done
}

for bucket in "${BUCKETS[@]}"; do
  scan_bucket "$bucket"
done

if [ "$INSPECT_FAILED" -ne 0 ]; then
  exit 3
fi
exit 0
