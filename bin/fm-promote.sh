#!/usr/bin/env bash
# Promote a scout task to a ship task in place: the crewmate keeps its window,
# worktree, and loaded context; only the contract changes. Flips kind= to ship in
# state/<task-id>.meta so fm-teardown.sh applies the full ship-task teardown protection
# again. Promotion also writes the crewmate's ship instructions to
# data/<task-id>/ship-instructions.md, appends that same superseding contract to
# data/<task-id>/brief.md for future relaunches, and prints the fm-send.sh command
# that delivers it to the current worker. Those instructions carry the
# scratch-state inventory, the clean
# default-branch base, the immutable ship branch, and - rendered from
# bin/fm-dod-lib.sh, the single owner an ordinary ship brief also uses - the
# mode-specific Definition of done, so a promoted worker receives exactly the same
# delivery contract as a briefed one, including the no-mistakes mode's ask-user
# escalation rule, --yes ban and contract intent instructions. The contract a
# promoted no-mistakes run receives is the one the scout's fresh spawn pinned in
# the task record; a scout with no pin starts runs on the captain's words
# instead. Promotion writes no new contract.
# The instructions also carry `# Task` with
# `## Captain's intent` preserved from the scout brief and promotion's ship-time
# instructions under `## Firstmate spec`; the scout-time spec remains context but
# is not relabeled as the ship spec. Promotion refuses leftover `{TASK}` /
# `{FIRSTMATE_SPEC}` placeholders and a `## Captain's intent` line opening with
# a Captain label or address (bin/fm-dod-lib.sh). A pre-subsection scout
# brief contributes only Task lines explicitly marked as captain words to intent,
# read outside fenced blocks and indented examples so a quoted `Captain:` sample
# never passes the provenance gate as the ask (bin/fm-dod-lib.sh).
# A scout records no delivery posture, so promotion is where this task's delivery
# contract is decided: --mode, --yolo, and the ship branch resolved from
# --branch-prefix are written into the meta alongside the kind= flip. Firstmate resolves all three at promotion time, having just
# read the scout's report (AGENTS.md section 7 and the crew-brief-authoring skill); data/projects.md holds the
# captain's standing posture as context, and this script never looks that posture
# up. The registry IS read for one thing only: the project's forge binding, which
# is a project fact rather than a per-task decision, so promotion takes it from
# there instead of asking firstmate to remember it.
# no-mistakes-prod-only is a registry policy rather than a task mode and is refused.
# A scout spawned on a named base records base_branch= in its meta; promotion
# keeps that base as the ship's starting point and pull-request target, and
# refuses a mode that cannot carry one (bin/fm-dod-lib.sh fm_base_branch_valid).
# There is no --forge flag here: the binding comes from the registry, and for a
# task record naming no project it is none. bin/fm-brief.sh takes --forge instead
# because that script has no registry access at all, and bin/fm-spawn.sh checks
# its value against the registry; bin/fm-project-mode.sh's header owns the
# binding and bin/fm-dod-lib.sh owns what it changes for the worker, including
# the refusal of a forge on local-only.
# A governed assigned copy is attested by bin/fm-slot-provision-lib.sh before
# ship instructions or kind=ship are published, using the spawn-recorded scope
# or repeatable --owned-path <tracked-path> flags for a legacy scout with no recorded
# scope; flags never override a recorded scope. The installed
# provisioner owns repeat/reuse compatibility; dirty scratch, branch/scope changes,
# foreign active manifests, and create-only refusals stop promotion without a
# manifest-force path. Governed scouts keep their already-provisioned task branch.
# A refused promotion does nothing to the copy: it runs no checkout, switches no
# HEAD and deletes no branch. The copy stays where the refusal found it, which
# can be the task branch the provisioning step set, and the refusal says where
# that is (bin/fm-slot-provision-lib.sh fm_slot_provision). When the copy is
# left on the task branch, the task record names that branch (branch=), and the
# refusal names the branch and the next step. A retry then finds the task
# branch already checked out.
# Usage: fm-promote.sh <task-id> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off> [--branch-prefix <prefix>] [--owned-path <tracked-path>]... [--upstream-consent <host>/<owner>/<repo>]
# --upstream-consent records the captain's one-off approval for this task to
# publish to firstmate's own upstream repository; promotion applies the same
# self-repository publication gate as bin/fm-spawn.sh (bin/fm-role-lib.sh), so
# a promoted scout cannot gain authority a fresh ship spawn would be refused.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-task-copy-lib.sh
. "$SCRIPT_DIR/fm-task-copy-lib.sh"
# shellcheck source=bin/fm-slot-provision-lib.sh
. "$SCRIPT_DIR/fm-slot-provision-lib.sh"

MODE=
YOLO=
BRANCH_PREFIX=fm/
SLOT_OWNED_PATHS=()
MODE_SET=0
YOLO_SET=0
FORGE=none
UPSTREAM_CONSENT=
UPSTREAM_CONSENT_SET=0
POS=()
POS_COUNT=0
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      yolo) YOLO=$a; YOLO_SET=1 ;;
      branch-prefix) BRANCH_PREFIX=$a ;;
      owned-path) SLOT_OWNED_PATHS+=("$a") ;;
      upstream-consent) UPSTREAM_CONSENT=$a; UPSTREAM_CONSENT_SET=1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --yolo) want_value=yolo ;;
    --yolo=*) YOLO=${a#--yolo=}; YOLO_SET=1 ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*) BRANCH_PREFIX=${a#--branch-prefix=} ;;
    --owned-path) want_value=owned-path ;;
    --owned-path=*) SLOT_OWNED_PATHS+=("${a#--owned-path=}") ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*) UPSTREAM_CONSENT=${a#--upstream-consent=}; UPSTREAM_CONSENT_SET=1 ;;
    *) POS+=("$a"); POS_COUNT=$((POS_COUNT + 1)) ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }
[ "$POS_COUNT" -ge 1 ] || { echo "usage: fm-promote.sh <task-id> --mode <direct-PR|pr|local-only> --yolo <on|off>" >&2; exit 1; }
[ "$MODE_SET" -eq 1 ] || {
  echo "error: promotion requires --mode <direct-PR|pr|local-only>; decide it now from the scout's findings and the project's registered posture in data/projects.md" >&2
  exit 1
}
[ "$YOLO_SET" -eq 1 ] || {
  echo "error: promotion requires --yolo <on|off>; it is this task's merge authority, not a project lookup" >&2
  exit 1
}
case "$MODE" in
  direct-PR|local-only) ;;
  pr|no-mistakes) MODE=direct-PR ;;
  no-mistakes-prod-only)
    echo "error: no-mistakes-prod-only is a registry policy, not a task mode; use direct-PR (or pr)" >&2
    exit 1 ;;
  *) echo "error: --mode must be one of direct-PR, pr, local-only (got '$MODE')" >&2; exit 1 ;;
esac
case "$YOLO" in
  on|off) ;;
  *) echo "error: --yolo must be on or off (got '$YOLO')" >&2; exit 1 ;;
esac
if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
  [ -n "$UPSTREAM_CONSENT" ] || { echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2; exit 1; }
  if [ "$MODE" = local-only ]; then
    echo "error: --upstream-consent is meaningless on local-only, which publishes nothing; drop it" >&2
    exit 1
  fi
  fm_role_scope_valid "$UPSTREAM_CONSENT" || {
    echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
    exit 1
  }
  UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT")
fi
# A posture this forge cannot carry is refused once the registry binding has been
# read. Merge authority on a Gerrit forge is refused rather than quietly dropped,
# on the captain's decision of 2026-09-15 (bin/fm-project-mode.sh's header carries
# it). The call right below the definition is kept deliberately as a guard on the
# mode and yolo posture; it cannot refuse on the forge, which stays none until the
# registry supplies it after the lock, so the post-registry call is the one that
# fires.
refuse_impossible_forge_posture() {
  fm_forge_valid_for_mode "$FORGE" "$MODE" fm-promote.sh || return 1
  if [ "$FORGE" = gerrit ] && [ "$YOLO" = on ]; then
    echo "error: --yolo on is refused for forge=gerrit: a Code-Review+2 is a positive attributed claim that a named human approved and firstmate must not manufacture one (captain's decision 2026-09-15); promote with --yolo off and take any landing on a current explicit captain instruction naming that concrete change" >&2
    return 1
  fi
  return 0
}
refuse_impossible_forge_posture || exit 1

ID=${POS[0]}
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
BRANCH="$BRANCH_PREFIX$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
  exit 1
fi
printf -v BRANCH_Q '%q' "$BRANCH"
CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
META_LOCK=
META_LOCK_HELD=0
TMP=
META=
SCOUT_BRIEF=
BRIEF_ORIGINAL=
BRIEF_REPLACEMENT=
promote_cleanup() {
  local status=$?
  [ -z "$TMP" ] || rm -f -- "$TMP" 2>/dev/null || true
  [ -z "$BRIEF_REPLACEMENT" ] || rm -f -- "$BRIEF_REPLACEMENT" 2>/dev/null || true
  if [ -n "$BRIEF_ORIGINAL" ] && [ -e "$BRIEF_ORIGINAL" ]; then
    mv -f -- "$BRIEF_ORIGINAL" "$SCOUT_BRIEF" 2>/dev/null || true
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    META_LOCK_HELD=0
    fm_lock_release "$META_LOCK" || true
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    CONTROL_LOCK_HELD=0
    fm_lock_release "$CONTROL_LOCK" || true
  fi
  return "$status"
}
trap promote_cleanup EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
"$FM_ROOT/bin/fm-guard.sh" || true
META="$STATE/$ID.meta"
[ -d "$STATE" ] || { echo "error: state dir not found: $STATE" >&2; exit 1; }
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
if ! fm_backlog_record_present "$META" "task record" "$STATE"; then
  echo "error: task record for $ID is unsafe or missing ($FM_BACKLOG_TRANSITION_ERROR)" >&2
  exit 1
fi
grep -qx 'kind=scout' "$META" || { echo "error: task $ID is not a scout task (kind=scout not in meta)" >&2; exit 1; }

# Unlike the mode and yolo above, the forge is not a per-task decision: it is the
# captain's project binding, so promotion takes it from the registry rather than
# from a flag firstmate must remember.
PROMOTE_PROJECT=$(sed -n 's/^project=//p' "$META" | head -n 1)
if [ -n "$PROMOTE_PROJECT" ]; then
  PROMOTE_PROJECT_NAME=$(basename "$PROMOTE_PROJECT")
  if ! PROMOTE_STANDING_FORGE=$("$FM_ROOT/bin/fm-project-mode.sh" --forge "$PROMOTE_PROJECT_NAME"); then
    echo "error: $ID cannot promote: the registry entry for $PROMOTE_PROJECT_NAME does not resolve to a delivery posture (see the refusal above); correct data/projects.md and promote again" >&2
    exit 1
  fi
  FORGE=${PROMOTE_STANDING_FORGE:-none}
  refuse_impossible_forge_posture || exit 1
fi
BASE_BRANCH=$(sed -n 's/^base_branch=//p' "$META" | head -n 1)
fm_base_branch_valid "$BASE_BRANCH" "$MODE" "$FORGE" "fm-promote.sh $ID" || exit 1
# The same self-repository publication gate bin/fm-spawn.sh applies to a fresh
# ship spawn runs here on the recorded project: a promoted scout reaches no
# greater upstream authority than the spawn path would grant.
if [ "$MODE" != local-only ] && [ -n "$PROMOTE_PROJECT" ]; then
  gate_rc=0
  fm_role_gate_self_publish "$FM_HOME" "$CONFIG" "$PROMOTE_PROJECT" "$FM_ROOT" "$UPSTREAM_CONSENT" "$MODE" || gate_rc=$?
  case $gate_rc in
  0 | 2) ;;
  *)
    echo "error: promotion refused for $ID: $FM_ROLE_PUB_DENIAL" >&2
    [ "$FM_ROLE_PUB_NEEDS_GRANT" != 1 ] || echo "error: to let this home publish to $FM_ROLE_PUB_TARGET, write 'maintainer $FM_ROLE_PUB_TARGET' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent $FM_ROLE_PUB_TARGET for this one task with the captain's explicit approval" >&2
    exit 1
    ;;
  esac
fi
PROMOTE_BASE_WORDS='default-branch base'
[ -z "$BASE_BRANCH" ] || PROMOTE_BASE_WORDS="copy of the base branch \`$BASE_BRANCH\`"
# An unbound project keeps the exact wording it always had.
PROMOTE_FORGE_WORDS=
[ "$FORGE" = none ] || PROMOTE_FORGE_WORDS=" forge=$FORGE"
PROMOTE_CONSENT_WORDS=
[ -z "$UPSTREAM_CONSENT" ] || PROMOTE_CONSENT_WORDS=" upstream-consent=$UPSTREAM_CONSENT"

SCOUT_BRIEF="$DATA/$ID/brief.md"
# Promotion re-checks only the two Task bodies, the scope it has always
# enforced: the contract was accepted at the scout's fresh spawn and promotion
# does not re-litigate it. The helper still lists both leftover
# bodies in one pass instead of stopping at the first.
if DISPATCH_PROBLEMS=$(fm_brief_dispatch_problems "$SCOUT_BRIEF" task-only); then
  echo "error: $SCOUT_BRIEF cannot be promoted; every unfinished Task body or malformed input is listed once:" >&2
  while IFS= read -r line; do
    printf '  %s\n' "$line" >&2
  done <<EOF
$DISPATCH_PROBLEMS
EOF
  echo "error: preserve the original ask in ## Captain's intent and fill the scout-time ## Firstmate spec; promotion generates a separate ship-time spec" >&2
  printf "error: repair: edit %s and replace {TASK} in ## Captain's intent and {FIRSTMATE_SPEC} in ## Firstmate spec before promotion\n" "$SCOUT_BRIEF" >&2
  exit 1
fi
if ! fm_brief_task_content_valid "$SCOUT_BRIEF"; then
  echo "error: $SCOUT_BRIEF must contain nonempty ## Captain's intent and ## Firstmate spec subsections (or a nonempty legacy # Task body) before promotion" >&2
  exit 1
fi
if ADDRESS_LINE=$(fm_brief_intent_address_line "$SCOUT_BRIEF"); then
  echo "error: $SCOUT_BRIEF ## Captain's intent has an operator-address line: $ADDRESS_LINE; write the captain's actual words without a Captain label or address before promotion, since the heading already records provenance" >&2
  exit 1
fi
if fm_brief_task_heading_present "$SCOUT_BRIEF" "## Captain's intent"; then
  INTENT_BODY=$(fm_brief_task_heading_body "$SCOUT_BRIEF" "## Captain's intent")
else
  TASK_BODY=$(fm_brief_heading_body "$SCOUT_BRIEF" "# Task")
  INTENT_BODY=$(fm_brief_marked_captain_words "$TASK_BODY")
fi
if [ -z "$(printf '%s' "$INTENT_BODY" | tr -d '[:space:]')" ]; then
  echo "error: $SCOUT_BRIEF has no provenance-marked Captain's intent; add the captain's actual words before promotion" >&2
  exit 1
fi

# Attest before publishing any ship instructions or changing kind=. Existing
# scouts retain the same owner, branch, and explicit scope; any incompatible
# declaration is the provisioner's refusal, not permission to replace a record.
promote_enforce_protected_scope() {
  local manifest path base_ref='' base_sha='' has_target=0
  local -a targets=() check_args=()
  for path in ${SLOT_OWNED_PATHS[@]+"${SLOT_OWNED_PATHS[@]}"}; do
    targets+=("$path")
    has_target=1
  done
  while IFS= read -r path; do
    [ -z "$path" ] || { targets+=("$path"); has_target=1; }
  done < <(sed -n 's/^slot_owned_path=//p' "$META")
  manifest=$(sed -n 's/^slot_manifest=//p' "$META" | head -n 1)
  if [ -n "$manifest" ] && [ -f "$manifest" ] && [ ! -L "$manifest" ]; then
    while IFS= read -r path; do
      [ -z "$path" ] || { targets+=("$path"); has_target=1; }
    done < <(python3 - "$manifest" 2>/dev/null <<'PY' || true
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
    for p in (doc.get("owned_paths") if isinstance(doc, dict) else []) or []:
        if isinstance(p, str) and p:
            print(p)
except Exception:
    pass
PY
)
  fi
  if [ -n "${PROMOTE_WORKTREE:-}" ] && [ -d "$PROMOTE_WORKTREE" ] &&
    git -C "$PROMOTE_WORKTREE" rev-parse --git-dir >/dev/null 2>&1; then
    while IFS= read -r path; do
      [ -z "$path" ] || { targets+=("$path"); has_target=1; }
    done < <(python3 - "$PROMOTE_WORKTREE" 2>/dev/null <<'PY' || true
import subprocess, sys
wt = sys.argv[1]
proc = subprocess.run(
    ["git", "-C", wt, "status", "--porcelain=v1", "--untracked-files=all", "-z"],
    capture_output=True, check=False,
)
if proc.returncode == 0 and proc.stdout:
    items = proc.stdout.split(b"\x00")
    i = 0
    while i < len(items):
        entry = items[i]
        i += 1
        if len(entry) < 4:
            continue
        xy = entry[:2].decode("ascii", errors="replace")
        rel = entry[3:].decode("utf-8", errors="replace")
        if rel:
            print(rel)
        if ("R" in xy or "C" in xy) and i < len(items):
            orig = items[i].decode("utf-8", errors="replace")
            i += 1
            if orig:
                print(orig)
PY
)
    base_sha=$(sed -n 's/^slot_base_sha=//p' "$META" | tail -n 1)
    if [ -n "$base_sha" ]; then
      base_ref=$base_sha
    elif [ -n "${BASE_BRANCH:-}" ] && git -C "$PROMOTE_WORKTREE" rev-parse --verify --quiet "origin/$BASE_BRANCH^{commit}" >/dev/null 2>&1; then
      base_ref="origin/$BASE_BRANCH"
    elif git -C "$PROMOTE_WORKTREE" rev-parse --verify --quiet "origin/main^{commit}" >/dev/null 2>&1; then
      base_ref="origin/main"
    elif git -C "$PROMOTE_WORKTREE" rev-parse --verify --quiet "refs/heads/main^{commit}" >/dev/null 2>&1; then
      base_ref="refs/heads/main"
    fi
    if [ -n "$base_ref" ]; then
      python3 "$SCRIPT_DIR/fm-enforcement-plane.py" check-diff \
        --repo "$PROMOTE_WORKTREE" --base "$base_ref" --head HEAD \
        --task-id "$ID" --meta "$META" --data-dir "$DATA" --no-fetch || return 1
    fi
  fi
  [ "$has_target" = 1 ] || return 0
  check_args=(check-scope --repo "$PROMOTE_PROJECT" --worktree "${PROMOTE_WORKTREE:-$PROMOTE_PROJECT}" --task-id "$ID" --meta "$META" --data-dir "$DATA")
  for path in ${targets[@]+"${targets[@]}"}; do
    check_args+=(--target "$path")
  done
  python3 "$SCRIPT_DIR/fm-enforcement-plane.py" "${check_args[@]+"${check_args[@]}"}"
}

PROMOTE_WORKTREE=$(sed -n 's/^worktree=//p' "$META" | head -n 1)
if [ "${#SLOT_OWNED_PATHS[@]}" -gt 0 ] && grep -q '^slot_owned_path=' "$META"; then
  echo "error: task $ID already records slot scope; --owned-path cannot override it" >&2
  exit 1
fi
promote_enforce_protected_scope || exit 1
if fm_slot_required "$PROMOTE_PROJECT" "$PROMOTE_WORKTREE" || grep -q '^slot_manifest=' "$META"; then
  if [ "${#SLOT_OWNED_PATHS[@]}" -eq 0 ]; then
    while IFS= read -r owned_path; do SLOT_OWNED_PATHS+=("$owned_path"); done < <(sed -n 's/^slot_owned_path=//p' "$META")
  fi
  fm_slot_require_scope ${SLOT_OWNED_PATHS[@]+"${SLOT_OWNED_PATHS[@]}"} || exit 1
  PROMOTE_SLOT_REPORT="$DATA/$ID/slot-provision-promote.${BASHPID:-$$}.json"
  fm_slot_provision fm_slot_run_local "$PROMOTE_PROJECT" "$PROMOTE_WORKTREE" "$ID" "$BRANCH" \
    "$PROMOTE_SLOT_REPORT" '' '' "${SLOT_OWNED_PATHS[@]}" || {
    # The refusal leaves the copy where it is, which can be the task branch the provisioning step set. The task record then
    # names that branch, so later scout commits land on the branch the record names.
    PROMOTE_ON=$(git -C "$PROMOTE_WORKTREE" branch --show-current 2>/dev/null) || PROMOTE_ON=
    if [ "$PROMOTE_ON" = "$BRANCH" ] && [ "$(sed -n 's/^branch=//p' "$META" | tail -n 1)" != "$BRANCH" ]; then
      TMP="$STATE/.$ID.meta.promote-refused.${BASHPID:-$$}"
      if grep -v '^branch=' "$META" > "$TMP" && echo "branch=$BRANCH" >> "$TMP" &&
        fm_backlog_atomic_transition publish "$TMP" "$META" "task record" "$STATE"; then
        TMP=
      else
        echo "error: the task record of $ID could not be updated to name branch $BRANCH, the branch the copy is on (${FM_BACKLOG_TRANSITION_ERROR:-write failed})" >&2
      fi
    fi
    PROMOTE_WHERE='a detached HEAD'
    [ -z "$PROMOTE_ON" ] || PROMOTE_WHERE="branch $PROMOTE_ON"
    echo "error: promotion of $ID was not admitted; the copy $PROMOTE_WORKTREE is on $PROMOTE_WHERE; next: keep scout work on it, resolve the provisioner's refusal above, then rerun bin/fm-promote.sh $ID" >&2
    exit 1
  }
fi

# The promoted worker must receive the same delivery contract an ordinary ship
# brief carries, so the mode-specific Definition of done is rendered from its
# single owner (bin/fm-dod-lib.sh) rather than summarised into a hint line. A
# promoted no-mistakes worker that never received the ask-user escalation rule or
# the --yes ban is the delivery hole this file used to leave open.
INSTRUCTIONS="$DATA/$ID/ship-instructions.md"
IFS= read -r -d '' PROMOTION_SHIP_SPEC <<EOF || true
If these promotion steps were already completed before a relaunch, preserve the existing \`$BRANCH_Q\` branch and continue from its current state; do not repeat them destructively.
1. **Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from. If either does not resolve to the worktree you were launched in, stop and escalate to firstmate.
2. Inventory this worktree's scratch state with \`git status\` and \`git log\` before changing anything.
3. Return to a clean $PROMOTE_BASE_WORDS, then create your branch: \`git checkout -b $BRANCH_Q --\`.
4. Carry over only the intended fix changes. Leave scratch commits, debug edits, and experiment files behind.
5. If you reproduced a bug, turn that reproduction into a regression test.
6. Treat the scout-time Firstmate spec and any unmarked legacy \`# Task\` text as investigation context, not captain intent or current ship-time instructions.
7. Everything else in your original instructions carries over unchanged: the status protocol; the instruction inbox and its acknowledgement; the escalation rules, including ask-user; and every safety rule, except where the current delivery contract below explicitly replaces scout-only delivery rules.
EOF
if [ "$FM_SLOT_PROVISIONED" = 1 ]; then
  PROMOTION_SHIP_SPEC="$(fm_slot_contract "$BRANCH")
Inventory the existing branch's commits and scratch state before changing it; preserve unrelated work and carry forward only the intended fix.
The original intent, current ship delivery rules, and status/inbox safety rules still apply."
fi
promote_delivery_contract() {
  cat <<EOF
# Current delivery mode contract
This task is now kind=ship with mode=$MODE$PROMOTE_FORGE_WORDS$PROMOTE_CONSENT_WORDS.
This section supersedes every earlier brief instruction about delivery mode.
These current ship instructions supersede the scout delivery rules and report-based Definition of done.
Any earlier "Never push" or scout-only delivery language in this file is superseded.
This replaces the scout rule limiting outside-worktree writes to the report and status file.
Keep project edits inside this worktree; keep proof and scratch output outside it, under \`$DATA/$ID/\` or a temporary directory.
Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
Leave the worktree clean before reporting done.
The mode-specific Definition of done below is the current delivery contract.

# Current ship safety rule
EOF
  fm_ship_rule_one "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH"
  printf '\n'
  fm_dod_block "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH" "$UPSTREAM_CONSENT" "$SCOUT_BRIEF"
}
mkdir -p "$DATA/$ID"
[ ! -d "$INSTRUCTIONS" ] || { echo "error: ship instructions path is a directory: $INSTRUCTIONS" >&2; exit 1; }
TMP="$DATA/$ID/.ship-instructions.md.${BASHPID:-$$}"
{
  cat <<EOF
Your scout task has been promoted to a ship task, mode=$MODE. Your window, worktree, and context stay as they are; only the contract below changes.

# Task
## Captain's intent
EOF
  printf '%s\n' "$INTENT_BODY"
  cat <<EOF

## Firstmate spec
$PROMOTION_SHIP_SPEC

EOF
  promote_delivery_contract
} > "$TMP" || { echo "error: could not render ship instructions for mode=$MODE" >&2; exit 1; }
mv "$TMP" "$INSTRUCTIONS"
TMP=
[ -f "$INSTRUCTIONS" ] && [ -r "$INSTRUCTIONS" ] || { echo "error: ship instructions were not published as a readable file: $INSTRUCTIONS" >&2; exit 1; }

# The current worker receives the instructions through fm-send, but a replacement
# worker is launched from brief.md. Publish the same explicit precedence contract
# there so a later relaunch cannot revive the original scout delivery rules.
BRIEF_REPLACEMENT="$DATA/$ID/.brief.md.promote.${BASHPID:-$$}"
{
  cat "$SCOUT_BRIEF"
  printf '\n\n'
  printf '# Current ship Firstmate spec\n%s\n\n' "$PROMOTION_SHIP_SPEC"
  promote_delivery_contract
} > "$BRIEF_REPLACEMENT" || {
  echo "error: could not render the promoted brief for mode=$MODE" >&2
  exit 1
}
BRIEF_ORIGINAL="$DATA/$ID/.brief.md.scout.${BASHPID:-$$}"
mv "$SCOUT_BRIEF" "$BRIEF_ORIGINAL" || {
  echo "error: could not stage the scout brief for promotion: $SCOUT_BRIEF" >&2
  exit 1
}
if ! mv "$BRIEF_REPLACEMENT" "$SCOUT_BRIEF"; then
  if mv "$BRIEF_ORIGINAL" "$SCOUT_BRIEF" 2>/dev/null; then
    BRIEF_ORIGINAL=
  fi
  echo "error: could not publish the promoted brief: $SCOUT_BRIEF" >&2
  exit 1
fi
BRIEF_REPLACEMENT=

TMP="$STATE/.$ID.meta.promote.${BASHPID:-$$}"
grep -v -e '^kind=' -e '^mode=' -e '^yolo=' -e '^branch=' -e '^upstream_consent=' -e '^fixed_family=' -e '^slot_manifest=' -e '^slot_base_sha=' -e '^slot_owned_path=' "$META" > "$TMP"
{
  echo "kind=ship"
  echo "mode=$MODE"
  echo "yolo=$YOLO"
  echo "branch=$BRANCH"
  if [ "$FM_SLOT_PROVISIONED" = 1 ]; then
    echo "slot_manifest=$FM_SLOT_MANIFEST"
    echo "slot_base_sha=$FM_SLOT_BASE_SHA"
    for owned_path in "${SLOT_OWNED_PATHS[@]}"; do echo "slot_owned_path=$owned_path"; done
  fi
  [ -z "$UPSTREAM_CONSENT" ] || echo "upstream_consent=$UPSTREAM_CONSENT"
} >> "$TMP"
if ! fm_backlog_atomic_transition publish "$TMP" "$META" "task record" "$STATE"; then
  rm -f -- "$TMP"
  TMP=
  echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
  exit 1
fi
TMP=
rm -f -- "$BRIEF_ORIGINAL" 2>/dev/null || true
BRIEF_ORIGINAL=
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0

HOME_Q=$(printf '%q' "$FM_HOME")
INSTRUCTIONS_Q=$(printf '%q' "$INSTRUCTIONS")
echo "promoted $ID to ship mode=$MODE yolo=$YOLO$PROMOTE_FORGE_WORDS (teardown protection restored)"
echo "wrote ship instructions for mode=$MODE$PROMOTE_FORGE_WORDS: $INSTRUCTIONS"
echo "next: FM_HOME=$HOME_Q bin/fm-send.sh fm-$ID \"\$(cat $INSTRUCTIONS_Q)\""
echo "choice: when fm-$ID has open keyed decisions, fm-send stops that send and lists them; add --resolve-key <key> after the target (one key per flag) when it answers one, or --answers-none when it answers none (rule: bin/fm-send.sh header, \"Decision closure\")"

promote_print_rechain_hint() {
  local consent_home=$1 work_home=$2 task_id=$3 id prefix
  prefix=
  [ "$consent_home" = "$FM_HOME" ] || prefix="FM_HOME=$(printf '%q' "$consent_home") "
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    [ "$(fm_pf_registry_get "$consent_home/state" "$id" state)" = delivered ] || continue
    echo "next: ${prefix}bin/fm-public-followup.sh rechain <new-obligation-id> --from $id --work-home $work_home --work-id $task_id --expected pr-merged"
  done <<EOF
$(fm_pf_registry_ids_for_work "$consent_home/state" "$work_home" "$task_id")
EOF
}

promote_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}

promote_resolve_primary_home() {
  local parent=$1 child=$2 mate_id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$mate_id" || return 1
  parent=$(promote_canonical_home "$parent") || return 1
  child=$(promote_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$mate_id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fmx_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fmx_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key \
    "$mate_id" "$child" || return 1
  printf '%s\n' "$parent"
}

promote_warn_parent_unresolved() {
  echo "warning: could not resolve the consent-holding parent home for secondmate $1; promotion succeeded, but any open public loop must be inspected and rechained from the parent." >&2
}

if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
  PROMOTE_MATE_ID=$(sed -n '1p' "$FM_HOME/.fm-secondmate-home" 2>/dev/null || true)
  PROMOTE_PARENT_RECORD=absent
  PROMOTE_PARENT_ROUTE=
  PROMOTE_DURABLE_PARENT=
  if [ -e "$FM_HOME/.fm-secondmate-parent" ] || [ -L "$FM_HOME/.fm-secondmate-parent" ]; then
    PROMOTE_PARENT_RECORD=invalid
    if fm_secondmate_parent_record_parse "$FM_HOME/.fm-secondmate-parent"; then
      PROMOTE_PARENT_RECORD=valid
      PROMOTE_PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PROMOTE_DURABLE_PARENT=$FM_SECONDMATE_PARENT_HOME
    fi
  fi
  if [ "$PROMOTE_PARENT_RECORD" = invalid ]; then
    promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
  elif [ "$PROMOTE_PARENT_ROUTE" = local ]; then
    PROMOTE_PARENT_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PROMOTE_DURABLE_PARENT}
    PROMOTE_PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      PROMOTE_LIVE_PARENT=$(promote_canonical_home "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") \
        || PROMOTE_PARENT_BINDINGS_MATCH=0
      PROMOTE_RECORDED_PARENT=$(promote_canonical_home "$PROMOTE_DURABLE_PARENT") \
        || PROMOTE_PARENT_BINDINGS_MATCH=0
      if [ "$PROMOTE_PARENT_BINDINGS_MATCH" = 1 ] \
          && [ "$PROMOTE_LIVE_PARENT" != "$PROMOTE_RECORDED_PARENT" ]; then
        PROMOTE_PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PROMOTE_PARENT_BINDINGS_MATCH" = 1 ] \
        && PROMOTE_PARENT=$(promote_resolve_primary_home \
          "$PROMOTE_PARENT_CANDIDATE" "$FM_HOME" "$PROMOTE_MATE_ID"); then
      if fm_pf_relay_active "$PROMOTE_PARENT"; then
        promote_print_rechain_hint "$PROMOTE_PARENT" "secondmate:$PROMOTE_MATE_ID" "$ID"
      fi
    else
      promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
    fi
  elif [ "$PROMOTE_PARENT_ROUTE" = remote ]; then
    PROMOTE_HOME_ENV_TOKEN=
    if [ -f "$FM_HOME/.env" ]; then
      PROMOTE_HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
    fi
    if [ -n "$PROMOTE_HOME_ENV_TOKEN" ]; then
      promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
    fi
  elif [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
    if fm_pf_relay_active "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME"; then
      if PROMOTE_PARENT=$(promote_resolve_primary_home \
          "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME" "$FM_HOME" "$PROMOTE_MATE_ID"); then
        promote_print_rechain_hint "$PROMOTE_PARENT" "secondmate:$PROMOTE_MATE_ID" "$ID"
      else
        promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
      fi
    fi
  elif fm_pf_relay_active "$FM_HOME"; then
    promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
  fi
elif fm_pf_relay_active "$FM_HOME"; then
  promote_print_rechain_hint "$FM_HOME" main "$ID"
fi
