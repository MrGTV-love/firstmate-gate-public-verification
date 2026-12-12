#!/usr/bin/env bash
# fm-skipped-copy-lib.sh - the one owner of releasing a pool copy that a spawn skipped and left leased in place.
#
# bin/fm-spawn.sh leases each copy it skips durably, in place, to the holder firstmate-skipped:<task> and records it in
# $DATA/<task>/skipped-copies.tsv (path, reason, holder, epoch, and optional acquisition endpoint), because Treehouse resets a copy when its shell exits and
# would hand it out again for the next get. Two callers release those leases here and nowhere else:
#   - bin/fm-spawn.sh, when it ends (success, failure or an interrupt), for each copy it skipped for a reason that is about
#     this task's own target alone (fm_skipped_copy_task_specific), so a spawn that fails or finishes leaves no such lease behind;
#   - bin/fm-release-skipped-copies.sh, for the rows of one task's record that an earlier spawn left behind.
# bin/fm-teardown.sh keeps its own landed-work release of the copies a task still holds at teardown (teardown_skipped_copies);
# this library never changes that rule.
#
# Only not_fast_forward and head_not_target are eligible for a return, for both callers. The reason alone never proves safety.
#   1. The row names exactly firstmate-skipped:<task> and the pool lists the copy once, held by exactly that holder. A copy now
#      held by anyone else, or known to be available, is not this task's to return: the row can be reconciled without a return.
#   2. The tree is clean including untracked files, with no tracked edit hidden by an index flag (fm_slot_hidden_work).
#   3. The configured or inferred base branch (fm_slot_return_base_branch) has no ignored collision at either pinned reset
#      ref, and HEAD is held by the pinned origin tracking ref, without a fetch. A local branch alone is not accepted.
#   4. After syncing the intent, recheck the tree and collisions, read the copy's pool process list fresh, require no cwd,
#      worktree lock, Vernant lease, recent contention or open handle, and recheck HEAD and both reset ref identities.
# Failed or unknown evidence keeps the lease and row. The guarded provider return must confirm the observed lease ID and
# holder, HEAD and actual reset commit before resetting. It must not terminate a newly active process or fall back to a
# different target. An older provider that cannot honor the conditions is not retried without them.
# Before returning, append and sync an `intent`: epoch, event, copy, holder, skip reason, HEAD, tracking ref, lease ID,
# and exact reset OID. A `released` result with the same evidence is synced before dropping the receipt. A refusal,
# interrupted return, or write failure can leave an open intent; an incomplete audit tail is never edited in place.
# Reconcile a complete open intent as `recovered-held` only when the same holder still has the exact acquisition, then
# prove any retry afresh. If pool evidence shows this task no longer holds it and the old acquisition is absent, append
# `recovered-released` with the original evidence before dropping the receipt. A replacement acquisition under the
# same holder, unknown identity, or pre-upgrade (seven-field) open intent requires operator inspection: keep both records.
# Completed seven-field intent/result pairs remain readable. No receipt is dropped before confirming the relevant audit.
#
# fm_skipped_copy_release <task> <record> <audit> [<project>] [<copy>...]
#   Considers every row of <record>, or only the rows of the named canonical copies. <project> is the main checkout whose pool
#   lists the copies (empty: each copy's own repository). Prints one line per decision to stderr. Returns 0 when every
#   considered row was released or dropped, 1 when one stays in the record, 2 when the record cannot be read.
#   Sets FM_SKIPPED_COPY_RELEASED (one canonical path per line) and FM_SKIPPED_COPY_KEPT (rows left in the record).
#   FM_SKIPPED_COPY_QUIET_KEEP=1 hides the lines about rows left leased (a first pass of a caller that tries again).
# Needs jq, git, lsof, python3 and treehouse, and the caller's bin/fm-timeout-lib.sh, bin/fm-task-copy-lib.sh and
# bin/fm-slot-provision-lib.sh sourced; any one it cannot run keeps every lease.

FM_SKIPPED_COPY_RELEASED=
FM_SKIPPED_COPY_KEPT=0
FM_SKIPPED_COPY_WHY=
FM_SKIPPED_COPY_HEAD=
FM_SKIPPED_COPY_REF=
FM_SKIPPED_COPY_RESET_REFS=
# A process id no process chain can contain: with it, fm_slot_holders_or_skip excuses no pane and no launcher.
FM_SKIPPED_COPY_NO_PANE=2147483646

# The reasons a skip is about this task's own target alone: HEAD is not an ancestor of the target, or is ahead of it. Both
# compare the copy with the target the spawn asked for and say nothing about the copy's own work. No other reason authorizes
# a release through this library.
fm_skipped_copy_task_specific() { # <reason>
  case "${1:-}" in
    not_fast_forward | head_not_target) return 0 ;;
  esac
  return 1
}

# The main checkout of the repository a pool copy belongs to (the directory `treehouse status` is read from), or the copy
# itself when it is a repository of its own.
fm_skipped_copy_project() { # <canonical copy>
  local common
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  if [ "$(basename "$common")" = .git ]; then dirname "$common"; else printf '%s\n' "$1"; fi
}

# Report the first open handle at or under this copy. Consume the whole listing so an error or timeout after a plausible
# prefix cannot look like a complete scan. A failed scan is unknown even if it emitted a match.
fm_skipped_copy_open_handles() ( # <canonical copy>
  set -o pipefail
  # measured: value=60 date=2026-11-19 host=Mac-Studio margin=25x (the system-wide listing took 1.87 s to 2.43 s, about 89000 rows, with other suites running)
  fm_run_timed 60 lsof -n -P -w -F pn </dev/null 2>/dev/null | FM_SKIPPED_SCAN_ROOT=$1 awk '
    BEGIN { root = ENVIRON["FM_SKIPPED_SCAN_ROOT"] }
    /^p/ { if ($0 !~ /^p[0-9]+$/) exit 1; pid = substr($0, 2); next }
    !pid { exit 1 }
    /^n/ && !found {
      name = substr($0, 2)
      if (name == root || index(name, root "/") == 1) { print pid " " name; found = 1 }
    }
    END { if (!pid) exit 1 }'
)

# The pool may be read for reconciliation or for the last check before provider invocation. Both use the same row rules.
fm_skipped_copy_pool_row() { # <canonical copy> <project>
  local json
  fm_task_copy_current_pool_listing "$2" || return 1
  json=$FM_TASK_COPY_CURRENT_POOL_JSON
  fm_slot_pool_rows_valid "$json" || return 1
  jq -r --arg p "$1" '[.[] | select(.path == $p)] as $m
    | if ($m | length) == 0 then empty
      elif ($m | length) > 1 then ["H", "P?", "S-", "K0", "I"]
      else $m[0] | ["H" + (if (.lease_holder // "" | type) == "string" then (.lease_holder // "") else "" end),
        "P" + (if (.processes | type) == "array" then (.processes | length | tostring) else "?" end),
        "S" + (if (.status | type) == "string" then .status else "-" end),
        "K" + (if (.lease_holder // "" | type) == "string" then "1" else "0" end),
        "I" + (if (.lease_id | type) == "string" and (.lease_id | test("^[A-Za-z0-9._:-]+$")) then .lease_id else "" end)] end | @tsv' <<<"$json" 2>/dev/null
}

fm_skipped_copy_no_pool_processes() { # <process-count>
  if [ "$1" = '?' ]; then
    FM_SKIPPED_COPY_WHY="its pool row has no list of the processes running in it, so nobody is not proved"
    return 1
  elif [ "${1:-1}" != 0 ]; then
    FM_SKIPPED_COPY_WHY="${1:-some} process(es) are running inside it"
    return 1
  fi
  return 0
}

# Capture both candidates for the configured/inferred base. A missing local ref is allowed; an unreadable one is not.
fm_skipped_copy_reset_refs() { # <copy> <base branch>
  local local_ref="refs/heads/$2" local_tip remote_tip rc=0
  remote_tip=$(git -C "$1" rev-parse --verify --quiet "refs/remotes/origin/$2^{commit}" 2>/dev/null) && [ -n "$remote_tip" ] || return 1
  local_tip=$(git -C "$1" rev-parse --verify --quiet "$local_ref^{commit}" 2>/dev/null) || rc=$?
  if [ "$rc" = 1 ]; then
    rc=0
    git -C "$1" show-ref --verify --quiet "$local_ref" 2>/dev/null || rc=$?
    [ "$rc" = 1 ] || return 1
    local_tip=-
  elif [ "$rc" != 0 ] || [ -z "$local_tip" ]; then
    return 1
  fi
  printf '%s %s\n' "$local_tip" "$remote_tip"
}

fm_skipped_copy_prove_worktree() { # <copy> <base branch> <pinned local and remote tips>
  local copy=$1 branch=$2 refs=$3 dirt hidden ignored tip local_tip remote_tip
  read -r local_tip remote_tip <<<"$refs"
  if ! dirt=$(GIT_OPTIONAL_LOCKS=0 git -C "$copy" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || [ -n "$dirt" ]; then
    FM_SKIPPED_COPY_WHY="it is not clean, or its status cannot be read"
    return 1
  fi
  if ! hidden=$(fm_slot_hidden_work "$copy") || [ -n "$hidden" ]; then
    FM_SKIPPED_COPY_WHY="a tracked edit is hidden by an index flag, or the flags cannot be read"
    return 1
  fi
  for tip in "$local_tip" "$remote_tip"; do
    [ "$tip" != - ] || continue
    if ! ignored=$(fm_slot_ignored_collisions "$copy" "$tip") || [ -n "$ignored" ]; then
      FM_SKIPPED_COPY_WHY="ignored files sit where the branch a return resets it to ($branch) tracks a path${ignored:+ ($ignored)}, or they cannot be compared with it"
      return 1
    fi
  done
  return 0
}

# Initial proof pins the exact HEAD and tips the worktree proof used, and verifies no active holder or open handle before recording intent.
fm_skipped_copy_prove() { # <canonical copy> <process-count> <reason> [<project>]
  local copy=$1 branch head refs project=${4:-} handles
  FM_SKIPPED_COPY_WHY=
  if ! fm_skipped_copy_task_specific "$3"; then
    FM_SKIPPED_COPY_WHY="only not_fast_forward and head_not_target may be released by this command or by spawn cleanup"
    return 1
  fi
  fm_skipped_copy_no_pool_processes "$2" || return 1
  if ! branch=$(fm_slot_return_base_branch "$copy") || [ -z "$branch" ]; then
    FM_SKIPPED_COPY_WHY="the branch a return resets it to cannot be read, so its HEAD cannot be compared with it"
    return 1
  fi
  if ! head=$(git -C "$copy" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || [ -z "$head" ]; then
    FM_SKIPPED_COPY_WHY="its HEAD cannot be read"
    return 1
  fi
  if ! refs=$(fm_skipped_copy_reset_refs "$copy" "$branch"); then
    FM_SKIPPED_COPY_WHY="origin/$branch does not exist in it, or the reset refs cannot be read"
    return 1
  fi
  if ! git -C "$copy" merge-base --is-ancestor "$head" "${refs#* }" >/dev/null 2>&1; then
    FM_SKIPPED_COPY_WHY="its HEAD ${head:0:12} holds a commit that origin/$branch does not have, and a return would unhook it"
    return 1
  fi
  fm_skipped_copy_prove_worktree "$copy" "$branch" "$refs" || return 1
  if ! FM_SLOT_PANE_PID=$FM_SKIPPED_COPY_NO_PANE FM_SLOT_ENDPOINT_PID='' FM_SLOT_ENDPOINT_START='' FM_SLOT_SPAWN_PID=$$ FM_SLOT_PREPARED=0 \
    fm_slot_holders_or_skip "$copy" "$project" >/dev/null 2>&1; then
    FM_SKIPPED_COPY_WHY="a process has it as its working directory, a git worktree lock or a live lease is set on it, or its holders cannot be read"
    return 1
  fi
  if ! handles=$(fm_skipped_copy_open_handles "$copy"); then
    FM_SKIPPED_COPY_WHY="the open files of the system cannot be listed, so no open file inside it is not proved"
    return 1
  fi
  if [ -n "$handles" ]; then
    FM_SKIPPED_COPY_WHY="a process has a file open inside it (pid and file: $handles)"
    return 1
  fi
  FM_SKIPPED_COPY_HEAD=$head
  FM_SKIPPED_COPY_REF="refs/remotes/origin/$branch"
  FM_SKIPPED_COPY_RESET_REFS=$refs
}

# Recheck after the synced intent, with the slow worktree checks before the activity and final Git identity checks.
fm_skipped_copy_prove_current() { # <canonical copy> <project> <required holder> <expected lease ID>
  local copy=$1 project=$2 holder=$3 expected_id=$4 row lease_holder procs holder_known lease_id handles branch head refs
  fm_skipped_copy_prove_worktree "$copy" "${FM_SKIPPED_COPY_REF#refs/remotes/origin/}" "$FM_SKIPPED_COPY_RESET_REFS" || return 1
  fm_task_copy_forget_pool_listings
  if ! row=$(fm_skipped_copy_pool_row "$copy" "$project") || [ -z "$row" ]; then
    FM_SKIPPED_COPY_WHY="the copy's current pool row cannot be read"
    return 1
  fi
  IFS=$'\t' read -r lease_holder procs _ holder_known lease_id <<<"$row"
  if [ "$holder_known" != K1 ] || [ "$lease_holder" != "H$holder" ] || [ "$lease_id" != "I$expected_id" ]; then
    FM_SKIPPED_COPY_WHY="the current pool row does not prove the same lease acquisition and holder"
    return 1
  fi
  fm_skipped_copy_no_pool_processes "${procs#P}" || return 1
  # No pane, launcher or endpoint is excused: the shared holder rule still checks cwd, the worktree lock and Vernant.
  if ! FM_SLOT_PANE_PID=$FM_SKIPPED_COPY_NO_PANE FM_SLOT_ENDPOINT_PID='' FM_SLOT_ENDPOINT_START='' FM_SLOT_SPAWN_PID=$$ FM_SLOT_PREPARED=0 \
    fm_slot_holders_or_skip "$copy" "$project" >/dev/null 2>&1; then
    FM_SKIPPED_COPY_WHY="a process has it as its working directory, a git worktree lock or a live lease is set on it, or its holders cannot be read"
    return 1
  fi
  if ! handles=$(fm_skipped_copy_open_handles "$copy"); then
    FM_SKIPPED_COPY_WHY="the open files of the system cannot be listed, so no open file inside it is not proved"
    return 1
  fi
  if [ -n "$handles" ]; then
    FM_SKIPPED_COPY_WHY="a process has a file open inside it (pid and file: $handles)"
    return 1
  fi
  if ! branch=$(fm_slot_return_base_branch "$copy") || [ "refs/remotes/origin/$branch" != "$FM_SKIPPED_COPY_REF" ] ||
    ! refs=$(fm_skipped_copy_reset_refs "$copy" "$branch") || [ "$refs" != "$FM_SKIPPED_COPY_RESET_REFS" ] ||
    ! head=$(git -C "$copy" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || [ "$head" != "$FM_SKIPPED_COPY_HEAD" ]; then
    FM_SKIPPED_COPY_WHY="its verified HEAD or reset refs changed or cannot be read after the intent"
    return 1
  fi
}

# fm_skipped_copy_audit_sync <audit>: forces the audit file and the directory that holds it to disk. Returns 1 when it cannot
# (an audit file that does not exist, a failed fsync, a missing python3): the caller then treats the ledger as not confirmed.
fm_skipped_copy_audit_sync() {
  python3 -I -c '
import os, sys
path = sys.argv[1]
fd = os.open(path, os.O_RDONLY)
try:
    os.fsync(fd)
finally:
    os.close(fd)
dfd = os.open(os.path.dirname(os.path.abspath(path)), os.O_RDONLY)
try:
    os.fsync(dfd)
finally:
    os.close(dfd)
' "$1" >/dev/null 2>&1
}

# Validate the same bytes for reads and appends. A result must close the matching intent; a partial or malformed row
# anywhere makes the audit unusable. In particular, do not append after a torn tail and accidentally complete it.
fm_skipped_copy_audit_io() { # <audit> pending <copy> <holder> | <audit> append <epoch> <event> <copy> <holder> <reason> <head> <ref> <lease-id> <reset-oid>
  python3 -I -c '
import fcntl, os, re, stat, sys

path, mode, *args = sys.argv[1:]
append = mode == "append"
args = tuple(map(os.fsencode, args))
intents = {}

oid = re.compile(rb"[0-9a-f]{40}|[0-9a-f]{64}")

def read_row(line, allow_legacy=True):
    if not line.endswith(b"\n") or any(c in line[:-1] for c in (b"\n", b"\r", b"\0")):
        raise ValueError("incomplete audit row")
    fields = line[:-1].split(b"\t")
    if len(fields) != 9 and not (allow_legacy and len(fields) == 7):
        raise ValueError("wrong audit field count")
    epoch, event, copy, holder, reason, head, ref = fields[:7]
    if (not epoch.isdigit() or not copy.startswith(b"/") or
            not holder or (holder.startswith(b"firstmate-skipped:") and not holder.split(b":", 1)[1]) or not reason or
            not oid.fullmatch(head) or
            not ref.startswith(b"refs/remotes/origin/") or ref == b"refs/remotes/origin/"):
        raise ValueError("malformed audit fields")
    if len(fields) == 9:
        lease_id, reset_oid = fields[7:]
        if not re.fullmatch(rb"[A-Za-z0-9._:-]+", lease_id) or not oid.fullmatch(reset_oid):
            raise ValueError("invalid bound audit identity")
    key, detail = (copy, holder), fields[4:]
    if event == b"intent" and key not in intents:
        intents[key] = detail
    elif event in (b"released", b"recovered-held", b"recovered-released") and intents.get(key) == detail:
        del intents[key]
    else:
        raise ValueError("unmatched audit event")

try:
    flags = os.O_RDWR | os.O_APPEND | os.O_CREAT if append else os.O_RDONLY
    try:
        fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    except FileNotFoundError:
        if not append:
            sys.exit(3)
        raise
    with os.fdopen(fd, "rb") as ledger:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("not a regular audit file")
        fcntl.flock(fd, (fcntl.LOCK_EX if append else fcntl.LOCK_SH) | fcntl.LOCK_NB)
        for line in ledger:
            read_row(line)
        if append:
            entry = b"\t".join(args) + b"\n"
            read_row(entry, allow_legacy=False)
            if os.write(fd, entry) != len(entry):
                raise OSError("short audit append")
        elif args in intents:
            sys.stdout.buffer.write(b"\t".join(intents[args]) + b"\n")
        else:
            sys.exit(3)
except (OSError, ValueError):
    sys.exit(2)
' "$@"
}

# A complete append is still unconfirmed until the audit file and its directory can be forced to disk.
fm_skipped_copy_audit_append() { # <audit> <event> <copy> <holder> <reason> <head> <ref> <lease-id> <reset-oid>
  local audit=$1 epoch
  shift
  epoch=$(date +%s) || return 1
  fm_skipped_copy_audit_io "$audit" append "$epoch" "$@" 2>/dev/null || return 1
  fm_skipped_copy_audit_sync "$audit"
}

# Returns 0 and prints the intent details (three legacy or five bound fields), 1 for none, 2 for an ambiguous audit.
fm_skipped_copy_audit_pending() { # <audit> <copy> <holder>
  local rc=0
  fm_skipped_copy_audit_io "$1" pending "$2" "$3" 2>/dev/null || rc=$?
  case "$rc" in 0) return 0 ;; 3) return 1 ;; esac
  return 2
}

# An open intent must have immutable evidence to be reconciled. Failure retains the intent and receipt; the caller may not
# retry that return automatically. The pool observation does not establish who performed any missing return.
fm_skipped_copy_reconcile() { # <audit> <copy> <holder> <held|free> <observed lease id> <observed holder>
  local pending rc=0 reason head ref pending_id reset_oid event
  FM_SKIPPED_COPY_WHY="the audit $1 cannot be read as a ledger, or its pending result cannot be recorded"
  pending=$(fm_skipped_copy_audit_pending "$1" "$2" "$3") || rc=$?
  case "$rc" in 1) return 0 ;; 0) ;; *) return 1 ;; esac
  IFS=$'\t' read -r reason head ref pending_id reset_oid <<<"$pending" || return 1
  if [ -z "$pending_id" ] || [ -z "$reset_oid" ]; then
    FM_SKIPPED_COPY_WHY="a legacy intent has no lease acquisition or reset identity; inspect the audit $1 and receipt before retrying"
    return 1
  fi
  if [ "$4" = held ]; then
    if [ "$5" != "$pending_id" ]; then
      FM_SKIPPED_COPY_WHY="the current lease acquisition does not match the pending intent in $1; inspect the audit and receipt before retrying"
      return 1
    fi
    event=recovered-held
  else
    if [ "$5" = "$pending_id" ] || { [ -n "$6" ] && [ -z "$5" ]; } || { [ -z "$6" ] && [ -n "$5" ]; }; then
      FM_SKIPPED_COPY_WHY="the pool does not prove the pending acquisition is gone; inspect the audit $1 and receipt before retrying"
      return 1
    fi
    event=recovered-released
  fi
  fm_skipped_copy_audit_append "$1" "$event" "$2" "$3" "$reason" "$head" "$ref" "$pending_id" "$reset_oid" || return 1
  echo "notice: the audit $1 held an intent to return $2 with no result; the pool's acquisition evidence is recorded as $event" >&2
  return 0
}

# Read and validate the entire receipt before acting on any row. Bash read alone cannot distinguish an interrupted read
# from EOF. A complete snapshot also lets the rewrite preserve the exact bytes of rows it retains.
fm_skipped_copy_record_snapshot() { # <record>
  python3 -I -c '
import sys
with open(sys.argv[1], "rb") as record:
    data = record.read()
if (data and not data.endswith(b"\n")) or b"\0" in data or b"\r" in data:
    sys.exit(1)
for line in data.split(b"\n")[:-1]:
    fields = line.split(b"\t")
    if len(fields) not in (4, 5) or not fields[0].startswith(b"/") or not all(fields[:4]) or not fields[3].isdigit():
        sys.exit(1)
sys.stdout.buffer.write(data)
' "$1" 2>/dev/null
}

# Both spawn append/readback and release compare/commit use the same stable lock beside the receipt. Do not unlink
# that lock when replacing or removing the receipt. Never hold it during pool discovery, proofs, or provider calls.
fm_skipped_copy_record_mutate() { # <record> <append|replace> <row|candidate>
  python3 -I -c '
import fcntl, os, stat, sys
record, mode, value = sys.argv[1:]

def regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    file = os.fdopen(fd, "rb")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        file.close()
        raise ValueError("not a regular file")
    return file

if mode == "replace":
    with regular(value, os.O_RDONLY) as candidate:
        os.fsync(candidate.fileno())
        any_kept = os.fstat(candidate.fileno()).st_size != 0
    expected = sys.stdin.buffer.read()

with regular(record + ".lock", os.O_RDWR | os.O_CREAT) as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    if mode == "append":
        row = os.fsencode(value)
        if any(c in row for c in (b"\n", b"\r", b"\0")):
            sys.exit(1)
        fields = row.split(b"\t")
        if len(fields) not in (4, 5) or not fields[0].startswith(b"/") or not all(fields[:4]) or not fields[3].isdigit():
            sys.exit(1)
        row += b"\n"
        with regular(record, os.O_RDWR | os.O_CREAT | os.O_APPEND) as receipt:
            fd = receipt.fileno()
            start = os.lseek(fd, 0, os.SEEK_END)
            if start and os.pread(fd, 1, start - 1) != b"\n":
                sys.exit(1)
            if os.write(fd, row) != len(row) or os.pread(fd, len(row), start) != row:
                sys.exit(1)
            os.fsync(fd)
        dfd = os.open(os.path.dirname(os.path.abspath(record)), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    elif mode == "replace":
        with regular(record, os.O_RDONLY) as original:
            if original.read() != expected:
                sys.exit(1)
        if any_kept:
            os.replace(value, record)
        else:
            os.unlink(record)
    else:
        sys.exit(1)
' "$@" 2>/dev/null
}

fm_skipped_copy_record_append() { # <record> <row without terminator>
  fm_skipped_copy_record_mutate "$1" append "$2"
}

fm_skipped_copy_record_replace() { # <candidate> <record>; original snapshot on stdin
  fm_skipped_copy_record_mutate "$2" replace "$1"
}

# fm_skipped_copy_release <task> <record> <audit> [<project>] [<copy>...]
fm_skipped_copy_release() {
  local task=$1 record=$2 audit=$3 project=${4:-} copy reason holder canonical row lease_holder procs holder_known
  local want="firstmate-skipped:$1" receipt receipts keep changed=0 rewrite_complete=0
  local pool_project wanted considered released_one rc=0 pool_status lease_id target_oid bound
  shift 4
  local -a only=("$@")
  FM_SKIPPED_COPY_RELEASED=
  FM_SKIPPED_COPY_KEPT=0
  if [ ! -f "$record" ] || [ -L "$record" ] || [ ! -r "$record" ]; then
    echo "error: the record $record is not a regular, readable file, so no skipped copy of $task is released" >&2
    return 2
  fi
  command -v jq >/dev/null 2>&1 || { echo "error: jq is not installed, so no skipped copy of $task is released" >&2; return 2; }
  if ! receipts=$(fm_skipped_copy_record_snapshot "$record"); then
    echo "error: the record $record could not be read as complete skipped-copy rows, so no skipped copy of $task is released" >&2
    return 2
  fi
  [ -n "$receipts" ] || return 0
  keep=$(mktemp "$record.keep.XXXXXXXX") || { echo "error: cannot write beside $record, so no skipped copy of $task is released" >&2; return 2; }
  # A pool listing an earlier step of the caller kept predates the leases and the returns of this pass: read it fresh.
  fm_task_copy_forget_pool_listings
  # A blank line cannot occur in a validated receipt. Reaching this sentinel proves the loop consumed the entire snapshot
  # and no staging write failed, even if the shell could not deliver the here-string or read all its bytes.
  while IFS= read -r receipt; do
    if [ -z "$receipt" ]; then
      rewrite_complete=1
      break
    fi
    IFS=$'\t' read -r copy reason holder _ <<<"$receipt" || break
    if [ "${#only[@]}" -gt 0 ]; then
      wanted=0
      for considered in "${only[@]}"; do
        [ "$considered" != "$copy" ] || wanted=1
      done
      if [ "$wanted" = 0 ]; then
        printf '%s\n' "$receipt" >> "$keep" || break
        continue
      fi
    fi
    if [ "$holder" != "$want" ] && [ "$holder" != "$task" ]; then
      # Only the exact holder this task's spawn leased under is this task's to release. A row naming anyone else (a copy the
      # spawn passed over because another holder's lease was already there) is never released, whatever the pool says.
      echo "notice: the record row for $copy names holder '$holder', not this task's $want or $task; that lease is not this task's, so nothing is released and the row is left as it is" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      continue
    fi
    canonical=$(fm_task_copy_canonical_dir "$copy") || canonical=
    if [ -z "$canonical" ] || [ ! -d "$canonical" ]; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: its recorded path cannot be resolved to a real pool copy, so nothing proves what it is (skipped for: $reason)" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    pool_project=$project
    [ -n "$pool_project" ] || pool_project=$(fm_skipped_copy_project "$canonical") || pool_project=
    if [ -z "$pool_project" ] || ! row=$(fm_skipped_copy_pool_row "$canonical" "$pool_project"); then
      # Unknown is never "none": a pool listing that cannot be read, or one row of it that cannot be read, keeps every lease.
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: the pool listing of ${pool_project:-its repository} cannot be read (skipped for: $reason)" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    if [ -z "$row" ]; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: it is not a slot of the pool $pool_project lists, so nothing proves it is a pool copy (skipped for: $reason)" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    # Each field carries a one-letter prefix so none is ever empty: tab is IFS whitespace, so read would merge an empty field.
    IFS=$'\t' read -r lease_holder procs pool_status holder_known lease_id <<<"$row"
    lease_holder=${lease_holder#H} procs=${procs#P} pool_status=${pool_status#S} holder_known=${holder_known#K}
    lease_id=${lease_id#I}
    if [ "$holder_known" != 1 ]; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: the pool lists it more than once, or its row does not say who holds the lease (skipped for: $reason)" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    if [ "$lease_holder" != "$holder" ]; then
      if [ -z "$lease_holder" ] && [ "$pool_status" != available ]; then
        # An empty holder with any state but the pool's own "available" is not proof the lease is gone.
        [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: the pool names no holder for it but does not list it as available (state '$pool_status') (skipped for: $reason)" >&2
        printf '%s\n' "$receipt" >> "$keep" || break
        FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
        continue
      fi
      if ! fm_skipped_copy_reconcile "$audit" "$canonical" "$holder" free "$lease_id" "$lease_holder"; then
        [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: keeping the row of $copy: $FM_SKIPPED_COPY_WHY (skipped for: $reason)" >&2
        printf '%s\n' "$receipt" >> "$keep" || break
        FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
        continue
      fi
      if [ -e "$audit" ] && ! fm_skipped_copy_audit_sync "$audit"; then
        # A result line may be visible in the ledger without having been confirmed on disk (an earlier run wrote it and could not
        # force it to disk): no row is dropped before the ledger is.
        [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: keeping the row of $copy: the audit $audit could not be forced to disk, so what it says about this copy is not yet confirmed (skipped for: $reason)" >&2
        printf '%s\n' "$receipt" >> "$keep" || break
        FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
        continue
      fi
      if [ -z "$lease_holder" ]; then
        echo "notice: skipped copy $copy is no longer leased to $holder (the pool lists it as available); there is nothing to release, and its record is dropped" >&2
      else
        echo "notice: skipped copy $copy is now leased to '$lease_holder', not $holder; it is not this task's to release, and its record is dropped" >&2
      fi
      changed=1
      continue
    fi
    if ! fm_skipped_copy_reconcile "$audit" "$canonical" "$holder" held "$lease_id" "$lease_holder"; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: leaving $copy leased to $holder: $FM_SKIPPED_COPY_WHY (skipped for: $reason)" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    if [ -z "$lease_id" ]; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || echo "warning: keeping the row of $copy: the current lease identity is unknown" >&2
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    if ! fm_skipped_copy_prove "$canonical" "$procs" "$reason" "$pool_project"; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || {
        echo "warning: leaving $copy leased to $holder: $FM_SKIPPED_COPY_WHY (skipped for: $reason)" >&2
        echo "  release it once that is cleared: bin/fm-release-skipped-copies.sh $task" >&2
      }
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    # No return without a line that names it: the intent is appended and forced to disk first, and a copy whose intent cannot be
    # recorded stays leased and recorded.
    target_oid=${FM_SKIPPED_COPY_RESET_REFS#* }
    if ! fm_skipped_copy_audit_append "$audit" intent "$canonical" "$holder" "$reason" "$FM_SKIPPED_COPY_HEAD" "$FM_SKIPPED_COPY_REF" "$lease_id" "$target_oid"; then
      [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" = 1 ] || {
        echo "warning: leaving $copy leased to $holder: its intent to return it could not be appended to the audit $audit, and no lease is returned without one (skipped for: $reason)" >&2
        echo "  release it once the audit can be written: bin/fm-release-skipped-copies.sh $task" >&2
      }
      printf '%s\n' "$receipt" >> "$keep" || break
      FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
      continue
    fi
    released_one=0
    bound=${FM_SKIPPED_RETURN_TIMEOUT:-120}
    case "$bound" in '' | 0* | *[!0-9]*) bound=120 ;; esac
    # Bind the provider to the remote commit that held the verified HEAD. Do not accept an inferred-base mismatch or fallback.
    # measured: value=120 date=2026-11-19 host=Mac-Studio margin=35x (one return of a scratch-pool copy took 3.436 s)
    if fm_skipped_copy_prove_current "$canonical" "$pool_project" "$holder" "$lease_id" &&
      (cd "$pool_project" && fm_run_timed "$bound" "${FM_TREEHOUSE_BIN:-treehouse}" return "$canonical" --if-lease-holder "$holder" \
        --if-lease-id "$lease_id" --if-head "$FM_SKIPPED_COPY_HEAD" --if-reset-ref "$target_oid" </dev/null) >/dev/null 2>&1; then
      released_one=1
    fi
    if [ "$released_one" = 1 ]; then
      FM_SKIPPED_COPY_RELEASED="${FM_SKIPPED_COPY_RELEASED}${canonical}"$'\n'
      if ! fm_skipped_copy_audit_append "$audit" released "$canonical" "$holder" "$reason" "$FM_SKIPPED_COPY_HEAD" "$FM_SKIPPED_COPY_REF" "$lease_id" "$target_oid"; then
        # The lease is returned and its intent is in the audit. Keep the receipt even if the result tore the audit tail.
        echo "warning: released $canonical but could not append its result to the audit $audit; its row is kept until the audit can be confirmed" >&2
        printf '%s\n' "$receipt" >> "$keep" || break
        FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
        continue
      fi
      echo "released: skipped copy $canonical (clean, idle, HEAD ${FM_SKIPPED_COPY_HEAD:0:12} is held by $FM_SKIPPED_COPY_REF; skipped for: $reason)" >&2
      changed=1
      continue
    fi
    # Leave the intent and receipt for reconciliation, whether the final proof refused or the provider outcome is unknown.
    if [ "${FM_SKIPPED_COPY_QUIET_KEEP:-0}" != 1 ]; then
      if [ -n "$FM_SKIPPED_COPY_WHY" ]; then
        echo "warning: not returning skipped copy $canonical: $FM_SKIPPED_COPY_WHY (skipped for: $reason); its row is kept" >&2
      else
        echo "warning: could not release the lease on skipped copy $canonical; its row is kept for reconciliation" >&2
      fi
      echo "  after the cause is cleared, retry: bin/fm-release-skipped-copies.sh $task" >&2
    fi
    printf '%s\n' "$receipt" >> "$keep" || break
    FM_SKIPPED_COPY_KEPT=$((FM_SKIPPED_COPY_KEPT + 1))
  done <<<"$receipts"$'\n'
  if [ "$rewrite_complete" != 1 ] || { [ "$changed" = 1 ] && ! fm_skipped_copy_record_replace "$keep" "$record" <<<"$receipts"; }; then
    rm -f -- "$keep"
    echo "error: the retained rows could not be committed to $record; this release pass did not replace the original receipt" >&2
    FM_SKIPPED_COPY_KEPT=$(awk 'END { print NR }' <<<"$receipts")
    return 2
  fi
  rm -f -- "$keep"
  [ "$FM_SKIPPED_COPY_KEPT" = 0 ] || rc=1
  return "$rc"
}
