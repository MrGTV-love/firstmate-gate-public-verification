#!/usr/bin/env bash
# fm-release-skipped-copies.sh - release the pool copies a spawn left leased as firstmate-skipped:<task>.
#
# Usage: fm-release-skipped-copies.sh <task-id> [--record <skipped-copies.tsv>]
#
# bin/fm-spawn.sh leases each copy it skips in place to the holder firstmate-skipped:<task> and records it in
# $DATA/<task>/skipped-copies.tsv. A spawn now releases the copies it skipped only because of its own target when it ends
# (bin/fm-skipped-copy-lib.sh owns the rule), but a spawn that failed before that fix left its leases behind with no task
# record, so bin/fm-teardown.sh refuses the task and nothing returned them. This command reads that record and releases each
# listed copy skipped for not_fast_forward or head_not_target whose proofs hold. bin/fm-skipped-copy-lib.sh owns the checks.
# It requires a Treehouse version supporting guarded lease, HEAD and reset-commit return; it does not fall back to
# a holder-only reset. It never uses --force. docs/configuration.md "Pool copies a spawn skipped" owns the operator rule.
# A row whose copy the pool now lists as held by someone else, or as available, is dropped from the record without any
# release (the lease is no longer this task's). A path that cannot be resolved, or that the pool does not list, is never
# released: it stays leased and recorded, with the reason, and the exit status says so.
# The command syncs an intent before any return, then records the result in skipped-copies-released.tsv beside the record.
# It uses that ledger to reconcile a return interrupted before its result or receipt update.
# The command reads the record of the home it runs in ($FM_HOME/data/<task>/skipped-copies.tsv); name another home's record
# with --record. It needs no task record and no project: each copy's own pool is found from the copy.
#
# Exit status: 0 every considered row was released or dropped; 1 at least one row stays in the record (each is named on stderr
# with its reason: a copy left leased, or a released copy whose audit line could not be completed yet); 2 the request or the
# record cannot be used.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  echo "usage: fm-release-skipped-copies.sh <task-id> [--record <skipped-copies.tsv>]" >&2
  exit 2
}

TASK=
RECORD=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --record)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      RECORD=$2
      shift
      ;;
    -h | --help) sed -n '2,/^set -eu/p' "${BASH_SOURCE[0]}" | sed '$d;s/^# \{0,1\}//' ; exit 0 ;;
    -*) usage ;;
    *)
      [ -z "$TASK" ] || usage
      TASK=$1
      ;;
  esac
  shift
done
[ -n "$TASK" ] || usage
case "$TASK" in
  *[!A-Za-z0-9._-]* | .* ) echo "error: '$TASK' is not a task id" >&2; exit 2 ;;
esac
[ -n "$RECORD" ] || RECORD="$DATA/$TASK/skipped-copies.tsv"
AUDIT="$(dirname "$RECORD")/skipped-copies-released.tsv"
if [ ! -f "$RECORD" ] || [ -L "$RECORD" ]; then
  echo "error: there is no record of skipped copies at $RECORD (nothing to release)" >&2
  exit 2
fi

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-task-copy-lib.sh
. "$SCRIPT_DIR/fm-task-copy-lib.sh"
# shellcheck source=bin/fm-slot-provision-lib.sh
. "$SCRIPT_DIR/fm-slot-provision-lib.sh"
# shellcheck source=bin/fm-skipped-copy-lib.sh
. "$SCRIPT_DIR/fm-skipped-copy-lib.sh"

rc=0
fm_skipped_copy_release "$TASK" "$RECORD" "$AUDIT" "" || rc=$?
released=0
[ -z "$FM_SKIPPED_COPY_RELEASED" ] || released=$(printf '%s' "$FM_SKIPPED_COPY_RELEASED" | grep -c .)
echo "fm-release-skipped-copies: $TASK: released $released, rows left in the record $FM_SKIPPED_COPY_KEPT (record $RECORD, audit $AUDIT)" >&2
exit "$rc"
