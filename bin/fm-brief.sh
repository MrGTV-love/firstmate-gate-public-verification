#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Ship and scout `# Task` sections have two subsections Firstmate
# fills before dispatch: `{TASK}` under `## Captain's intent` (the captain's
# own ask plus the context needed to read it, including the substance of any
# report, decision, or PR the ask refers to, without added speaker labels or
# direct address) and `{FIRSTMATE_SPEC}`
# under `## Firstmate spec` (build instructions, which are never the captain's
# intent). Its nested `### Out of scope` heading is scaffolded empty for Firstmate
# to fill with the task's exclusion list, which independent review reads as the
# task's stated boundary.
# bin/fm-spawn.sh refuses leftover placeholders and a `## Captain's intent` line
# opening with a Captain label or address. Secondmate charters still use a single
# `{TASK}` charter fill. Ship and scout briefs also end with the task-specific
# `## Definition Of Done (task)` section, which names the task's acceptance
# contract on a `contract=<absolute path>` line; this script writes a template
# at data/<task-id>/contract.md unless one is already there, and the contract is
# written with the define-done-and-grading skill. bin/fm-dod-lib.sh owns the
# section, the template and the three facts bin/fm-spawn.sh reads from the
# contract. Firstmate may adjust other
# sections when the task genuinely deviates (e.g. working an existing external
# PR instead of shipping a new one).
# Jev privacy markers: to keep project- or customer-sensitive brief text out of
# bin/fm-dispatch-resolve.sh requests, wrap it in these exact standalone lines:
#   <!-- dispatch-never-send:start -->
#   <!-- dispatch-never-send:end -->
# They need the exact opt-in line `# dispatch-never-send marked-sections` in
# config/dispatch-never-send. Missing opt-in or malformed markers with the
# reserved `dispatch-never-send` prefix stop the request; arbitrary spelling
# mistakes are not detected. The local brief and the worker's instructions
# keep the marked text; docs/configuration.md "Never-send list" owns the full
# contract.
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--role <ship|spec|builder>] [--branch-prefix <prefix>] [--base-branch <branch>] [--forge <none|gerrit|forgejo> [--shape squash]] [--guard-design [strict|standard|exempt-p12]] [--eval-design [strict|standard]] [--hook-design [strict|standard]] [--herdr-lab]
#        fm-brief.sh <task-id> <repo-name> --scout [--base-branch <branch>] [--herdr-lab]
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#   --guard-design, --eval-design, and --hook-design mark Row 1-3 design-gate
#   ship scopes on the brief (defaulting to strict when passed without a value)
#   and emit pre-code seal, custody, and evidence guidance. Refused on --scout
#   and --secondmate: read-only audits deliver report.md without ship-landing.
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   It offers the Lavish review loop only when `fm-bootstrap.sh lavish-compatible`
#   confirms the legacy board-compatibility floor; otherwise it asks for a text report.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} and {FIRSTMATE_SPEC} are filled
#   after scaffolding and the caller-supplied repo string cannot reliably
#   identify this repo. Briefs made without it carry a loud declaration so an
#   omitted contract cannot be silent.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads it:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, firstmate merges to local main
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# --branch-prefix <prefix> optionally overrides the ship branch's "fm/" prefix, so
# the resolved branch is "<prefix><task-id>" instead of the default "fm/<task-id>".
# Pass an empty prefix ("--branch-prefix ''") for a bare "<task-id>" branch, or a
# conventional prefix such as "fix/" - useful for a third-party project that does
# not use this tooling and should not see an "fm/"-branded branch or PR. Defaults
# to "fm/" when omitted, so every existing installation's branch names are
# unchanged. Like --mode, this script never reads data/projects.md for it: the
# registry's optional "branch=<prefix>" annotation (bin/fm-project-mode.sh's
# header owns that format and its --branch-prefix query) is the captain's
# standing per-project preference, and firstmate resolves it per task at intake
# and passes the explicit flag. Refused on --scout and --secondmate: a scout
# makes no branch and a charter is not a delivery contract.
# --base-branch <branch> starts the task from origin's <branch> instead of the
# repository default, for work that belongs on a named integration, feature, or
# release branch. It writes a "Base branch: <branch>" line under `# Setup`, which
# bin/fm-spawn.sh requires to agree with the same --base-branch it is passed to
# choose the copy's starting point, and a ship's
# Definition of done then targets that branch with its pull request.
# bin/fm-dod-lib.sh's fm_base_branch_valid owns which deliveries accept one.
# Refused on --secondmate.
# --review-of <task-id> scaffolds a scout brief that assigns an independent
# review of another task's delivered work. It writes "Reviewed task record:
# <absolute path>" as the first line under `## Firstmate spec`, naming that
# task's durable brief, which is the record of its adopted Definition Of Done
# and grading; the reviewed task's brief must exist when this runs.
# `--review-of none` writes "Reviewed task record: none" for work that has no
# task record, in which case the review's criteria are this brief's own task
# contract. bin/fm-spawn.sh refuses a dispatch while the line
# names a file that cannot be read. Refused on ship and secondmate briefs: an
# independent review delivers a report, not a PR, so it is not a ship task, and
# a charter is not a review assignment.
# --forge names the project's forge, defaults to none, and is orthogonal to --mode
# exactly as the registry's `forge=` token is. It is the captain's confirmed
# registry binding, read from data/projects.md at intake and passed here; this
# script never infers a forge and never looks the binding up, and bin/fm-spawn.sh
# refuses a brief whose forge disagrees with the registry. bin/fm-project-mode.sh's
# header owns what the binding means, and bin/fm-dod-lib.sh owns what `gerrit`
# and `forgejo` change in the Definition of done. On `forgejo` this script also
# names tea instead of gh-axi in the ship brief's forge-CLI rule. A forge on
# --mode local-only is refused, because that mode publishes nothing.
# --shape names how a forge=gerrit task is published, and only `squash` - one
# change - is accepted: `stack` is refused until a stack can be watched by its
# membership pinned when its watch is armed, because the merge watch follows one
# change.
# It defaults to squash on gerrit and is refused without it.
# --upstream-consent <host>/<owner>/<repo> records the captain's one-off
# approval for this one task to publish to that repository when it is
# firstmate's own upstream. It renders as an `upstream-consent=` token on the
# Delivery contract line, bin/fm-spawn.sh checks it against this home's role
# authority and records it in the task record, and bin/fm-promote.sh honors it
# the same way. Ship-only: a scout publishes nothing and a charter is not a
# delivery contract.
# --reconciled-source <declaration> records, for a local-only ship with no
# --base-branch, the sha256 of the exact reconciled-successor declaration the
# task starts from, as a `reconciled-source=` token on the Delivery contract line.
# bin/fm-spawn.sh --reconciled-source judges the declaration and its approval
# evidence (bin/fm-reconciled-source-lib.sh) and refuses unless the brief names
# the same bytes. This scaffold only binds the identity; it approves nothing.
# --project <dir> is the task's project directory, used to detect when a ship
# brief would publish to firstmate's own repository: for such a task this
# scaffold refuses a publishing mode that the home's role or recorded consent
# does not authorize, before the contract exists. Pass it on every ship
# scaffold so detection does not depend on the caller recognizing the repo;
# bin/fm-spawn.sh repeats the check at launch regardless.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line, followed by " forge=gerrit shape=squash"
# on Gerrit or " forge=forgejo" on Forgejo. bin/fm-spawn.sh reads that line and
# refuses to launch a ship task whose explicit --mode or registered forge
# disagrees, so an adjusted brief and the recorded task metadata cannot drift
# apart.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# The branch step also forbids a second tree inside the pool slot: Vernant's
# scripts/git-stability/start_task_worktree.py would nest a locked copy under
# the slot that no one owns the release of (bin/fm-teardown-nested-lib.sh and
# bin/fm-copy-sweep.sh only clean up after it). A Vernant rule or guard that
# demands a manifest or a second worktree becomes one blocked status line that
# names the single firstmate route question and slot-manifest key, not a tree
# the lane creates.
# Both crewmate scaffolds carry one shared rule against administering the
# infrastructure every lane shares - the no-mistakes daemon and the worktree pool
# their own slot came from - so ship and scout cannot drift apart. A secondmate
# charter omits it: that home allocates and returns slots for its own crewmates.
# --mode, --forge, and --shape are refused on scout and secondmate scaffolds: a
# scout's deliverable is a report rather than a merge, and a charter is not a
# delivery contract.
# There is no --yolo flag here. The worker never owns merge decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known wait expected to clear on its own, including
# the worker's own background work, pipeline or long command; blocked when
# firstmate must act. The first-sight alert remains; repeats use the long cadence.
# Emission-time syntax and legacy unknown-time handling are owned by
# bin/fm-status-record-lib.sh; each scaffold renders the stamp as a literal <epoch>
# placeholder the worker replaces with a numeric Unix time as it appends, so a
# scaffold never emits a substitution a file-write tool would copy through.
# Every scaffold also carries the steering-inbox receive-and-ack section:
# process state/<id>.inbox/*.msg in order and acknowledge each by moving it to
# handled/ (record, doorbell, and ladder owned by bin/fm-task-inbox-lib.sh).
# Ship tasks include a project-memory section bounding crewmate edits to a
# project's AGENTS.md/CLAUDE.md: only corrections of factually wrong
# information, including wrong information the task itself introduced - never
# additions of missing knowledge. A correction edits only the wrong text and
# never runs fm-ensure-agents-md.sh, whose inserted sections and created
# pointer file are themselves additions.
# Scaffolds carry no role scope: fm-spawn.sh supplies fm_brief_worker_role from
# fm-dod-lib.sh to every ship/scout launch brief, so this file never becomes a
# second owner of a contract that must stay current across relaunches.
# A home may carry standing worker instructions without editing this tracked
# script: when config/brief-include.md exists under the active home, ship and
# scout scaffolds append its text verbatim as their last section, "# Home brief
# additions", which defers to every other section of the brief. It goes last
# because the machine-read `# Task` heading resolves to its first match, so
# appended text can never shadow it; a later scout promotion appends its ship
# contract below it, which that position-free deference already covers. An
# absent or blank file changes nothing; a present path that is not a readable
# regular file, or text carrying its own "Delivery contract: mode=" line (which
# a later scout promotion could not outrank), stops the scaffold before
# anything is written. Secondmate charters never take it.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
IFS= read -r -d '' CREWMATE_PAUSE_INSTRUCTIONS <<EOF || true
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - when deliberately waiting for work or an external condition expected to clear on its own, including your own validation round.
   Before ending your turn with your own background shell or monitor still running, or before waiting on your own pipeline run or a long foreground command, append \`$PAUSED_VERB [at=<epoch>]: {job and completion condition}\` to the status file.
   Name what you are waiting for and what will let you resume; do not repeat the declaration on every poll.
   Do not declare active implementation or reasoning as a wait.
   Firstmate may still raise one first-sight alert; the declared wait then uses the existing long recheck cadence instead of repeated possible-wedge alarms.
   When you know when the wait clears, include \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) for a recheck at that time.
   Follow the resolution rule below when the wait clears, then resume the task.
   Use \`blocked:\` only for a concrete prerequisite firstmate must supply, never because a command or read wait exceeded your own time budget.
   Run long lint and test commands in the background through \`python3 $SCRIPT_DIR/fm-duration.py run <stable-command-key> -- <command...>\`, preserving stdout and stderr in task-local logs.
   Use stable keys: \`lint.full.whole\` for canonical lint, \`test.<script-path>\` for an individual suite, and \`no-mistakes.<step>\` for a wrapped pipeline drive call (the helper records imported per-step durations apart from it, under its own \`no-mistakes-step.<step>\` namespace, and they never set a limit); do not combine unrelated commands or scopes into one key.
   The helper scopes every key to the repository you run it in, so keep the short keys and never add a repository name yourself.
   The helper owns measured limits and explicit cold-start fallbacks; consult its \`--help\` rather than inventing a ceiling.
   Only that helper may append the owning home's duration table and file repeated-timeout work through its backlog wrapper outside your task directory; do not hand-write those records.
   Judge continued work by output growth and cumulative process-tree CPU time, not by how long your read waits.
   A self-imposed read wait ending is never a failure or stop reason: retain the running job and reattach until its actual result arrives.
   The helper stops a command only at a true extreme: 15 minutes with no output and no process-tree CPU progress; no wall-clock limit stops work that keeps progressing, and a \`no-mistakes.<step>\` key is exempt from the no-progress stop, because its client waits quietly on the shared daemon. Measured p99 x 3 (once the helper holds five samples for that key on this host) is only a slower_than_usual report line and never stops work that keeps making progress; an explicit bound you set yourself stays authoritative.
   A command run under that helper records its own timeout automatically, so never record it again by hand; use \`python3 $SCRIPT_DIR/fm-duration.py timeout <stable-command-key> <elapsed-ms> --event-id <unique-occurrence-id>\` only for a real limit that stopped a command outside the helper; a read wait of your own that expired while the command continues is not a timeout, so record nothing for it.
   Reuse the occurrence id when retrying a recording and never change the running command's result to a failure.
   The second timeout for that key automatically files owned backlog work with its measured lower bounds (for the repository's registered project when it has one, else for firstmate), and a recurrence after that work closes files new work; an expired read wait of your own never files work. Report the concrete repair obligation, never a final \`blocked: timeout\`.
EOF

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
case "$CONFIG" in /*) ;; *) CONFIG="$PWD/$CONFIG" ;; esac
KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
MODE=
MODE_SET=0
ROLE=ship
ROLE_SET=0
BRANCH_PREFIX=fm/
BRANCH_PREFIX_SET=0
BASE_BRANCH=
BASE_BRANCH_SET=0
REVIEW_OF=
REVIEW_OF_SET=0
REVIEW_RECORD=
FORGE=none
FORGE_SET=0
SHAPE=
SHAPE_SET=0
UPSTREAM_CONSENT=
UPSTREAM_CONSENT_SET=0
RECONCILED_SOURCE=
RECONCILED_SOURCE_COUNT=0
PROJECT_DIR=
PROJECT_DIR_SET=0
GUARD_DESIGN_SCOPE=
GUARD_DESIGN_SET=0
EVAL_DESIGN_SCOPE=
EVAL_DESIGN_SET=0
HOOK_DESIGN_SCOPE=
HOOK_DESIGN_SET=0
POS=()
POS_COUNT=0
want_value=
while [ $# -gt 0 ]; do
  a=$1
  shift
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      role) ROLE=$a; ROLE_SET=1 ;;
      branch-prefix) BRANCH_PREFIX=$a; BRANCH_PREFIX_SET=1 ;;
      base-branch) BASE_BRANCH=$a; BASE_BRANCH_SET=1 ;;
      review-of) REVIEW_OF=$a; REVIEW_OF_SET=1 ;;
      forge) FORGE=$a; FORGE_SET=1 ;;
      shape) SHAPE=$a; SHAPE_SET=1 ;;
      upstream-consent) UPSTREAM_CONSENT=$a; UPSTREAM_CONSENT_SET=1 ;;
      reconciled-source) RECONCILED_SOURCE=$a; RECONCILED_SOURCE_COUNT=$((RECONCILED_SOURCE_COUNT + 1)) ;;
      project) PROJECT_DIR=$a; PROJECT_DIR_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --role) want_value=role ;;
    --role=*) ROLE=${a#--role=}; ROLE_SET=1 ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*) BRANCH_PREFIX=${a#--branch-prefix=}; BRANCH_PREFIX_SET=1 ;;
    --base-branch) want_value="base-branch" ;;
    --base-branch=*) BASE_BRANCH=${a#--base-branch=}; BASE_BRANCH_SET=1 ;;
    --review-of) want_value=review-of ;;
    --review-of=*) REVIEW_OF=${a#--review-of=}; REVIEW_OF_SET=1 ;;
    --forge) want_value=forge ;;
    --forge=*) FORGE=${a#--forge=}; FORGE_SET=1 ;;
    --shape) want_value=shape ;;
    --shape=*) SHAPE=${a#--shape=}; SHAPE_SET=1 ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*) UPSTREAM_CONSENT=${a#--upstream-consent=}; UPSTREAM_CONSENT_SET=1 ;;
    --reconciled-source) want_value="reconciled-source" ;;
    --reconciled-source=*) RECONCILED_SOURCE=${a#--reconciled-source=}; RECONCILED_SOURCE_COUNT=$((RECONCILED_SOURCE_COUNT + 1)) ;;
    --project) want_value="project" ;;
    --project=*) PROJECT_DIR=${a#--project=}; PROJECT_DIR_SET=1 ;;
    --guard-design)
      GUARD_DESIGN_SET=1
      if [ $# -gt 0 ]; then
        case "$1" in
          strict|standard|exempt-p12) GUARD_DESIGN_SCOPE=$1; shift ;;
          -*) GUARD_DESIGN_SCOPE=strict ;;
          *)
            if [ "$POS_COUNT" -ge 2 ]; then
              GUARD_DESIGN_SCOPE=$1; shift
            else
              GUARD_DESIGN_SCOPE=strict
            fi
            ;;
        esac
      else
        GUARD_DESIGN_SCOPE=strict
      fi
      ;;
    --guard-design=*) GUARD_DESIGN_SCOPE=${a#--guard-design=}; GUARD_DESIGN_SET=1 ;;
    --eval-design)
      EVAL_DESIGN_SET=1
      if [ $# -gt 0 ]; then
        case "$1" in
          strict|standard) EVAL_DESIGN_SCOPE=$1; shift ;;
          -*) EVAL_DESIGN_SCOPE=strict ;;
          *)
            if [ "$POS_COUNT" -ge 2 ]; then
              EVAL_DESIGN_SCOPE=$1; shift
            else
              EVAL_DESIGN_SCOPE=strict
            fi
            ;;
        esac
      else
        EVAL_DESIGN_SCOPE=strict
      fi
      ;;
    --eval-design=*) EVAL_DESIGN_SCOPE=${a#--eval-design=}; EVAL_DESIGN_SET=1 ;;
    --hook-design)
      HOOK_DESIGN_SET=1
      if [ $# -gt 0 ]; then
        case "$1" in
          strict|standard) HOOK_DESIGN_SCOPE=$1; shift ;;
          -*) HOOK_DESIGN_SCOPE=strict ;;
          *)
            if [ "$POS_COUNT" -ge 2 ]; then
              HOOK_DESIGN_SCOPE=$1; shift
            else
              HOOK_DESIGN_SCOPE=strict
            fi
            ;;
        esac
      else
        HOOK_DESIGN_SCOPE=strict
      fi
      ;;
    --hook-design=*) HOOK_DESIGN_SCOPE=${a#--hook-design=}; HOOK_DESIGN_SET=1 ;;
    # yolo never reaches the worker: it is firstmate's merge authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's merge posture" >&2; exit 1 ;;
    *) POS+=("$a"); POS_COUNT=$((POS_COUNT + 1)) ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

validate_design_gate_flags() {
  if [ "$KIND" != ship ]; then
    if [ "$GUARD_DESIGN_SET" -eq 1 ] || [ "$EVAL_DESIGN_SET" -eq 1 ] || [ "$HOOK_DESIGN_SET" -eq 1 ]; then
      if [ "$KIND" = scout ]; then
        echo "error: --guard-design, --eval-design, and --hook-design apply only to mutating ship briefs; for read-only guard or hook audits scaffold with --scout (using guard-design and hook-audit skills, delivering data/<task-id>/report.md without ship-landing or readiness.json)" >&2
      else
        echo "error: --guard-design, --eval-design, and --hook-design apply only to ship briefs; a secondmate charter is not a delivery contract" >&2
      fi
      exit 1
    fi
    return 0
  fi
  if [ "$GUARD_DESIGN_SET" -eq 1 ]; then
    case "$GUARD_DESIGN_SCOPE" in
      strict|standard|exempt-p12) ;;
      *) echo "error: --guard-design must be one of strict, standard, exempt-p12 (got '$GUARD_DESIGN_SCOPE')" >&2; exit 1 ;;
    esac
  fi
  if [ "$EVAL_DESIGN_SET" -eq 1 ]; then
    case "$EVAL_DESIGN_SCOPE" in
      strict|standard) ;;
      *) echo "error: --eval-design must be one of strict, standard (got '$EVAL_DESIGN_SCOPE')" >&2; exit 1 ;;
    esac
  fi
  if [ "$HOOK_DESIGN_SET" -eq 1 ]; then
    case "$HOOK_DESIGN_SCOPE" in
      strict|standard) ;;
      *) echo "error: --hook-design must be one of strict, standard (got '$HOOK_DESIGN_SCOPE')" >&2; exit 1 ;;
    esac
  fi
}

validate_design_gate_flags

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <direct-PR|pr|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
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
  case "$ROLE" in
    ship|spec|builder) ;;
    *) echo "error: --role must be one of ship, spec, builder (got '$ROLE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
elif [ "$ROLE_SET" -eq 1 ]; then
  echo "error: --role applies only to ship briefs; a scout or secondmate does not use ship role confinement" >&2
  exit 1
fi

# A ship branch's prefix is optional per-project cosmetics, not a delivery
# decision, but it still only makes sense where a branch is actually created.
if [ "$KIND" != ship ] && [ "$BRANCH_PREFIX_SET" -eq 1 ]; then
  echo "error: --branch-prefix applies only to ship briefs; a scout makes no branch and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
case "$BRANCH_PREFIX" in
  *' '*) echo "error: --branch-prefix must not contain a space (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
  -*) echo "error: --branch-prefix must not start with '-' (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
esac
# The forge is validated against the same closed set the renderers enforce, so a
# typo or an impossible mode/forge pair stops here rather than reaching a worker.
if [ "$KIND" = ship ]; then
  fm_forge_valid_for_mode "$FORGE" "$MODE" "fm-brief.sh --forge" || exit 1
  if [ "$FORGE" = gerrit ]; then
    [ "$SHAPE_SET" -eq 1 ] || SHAPE=squash
    case "$SHAPE" in
      squash) ;;
      stack)
        echo "error: --shape stack is refused: a stack is several changes, and it must be watched by its membership pinned when its watch is armed, which this fleet does not yet do - the merge watch follows exactly one change, so a stack's wake could report one change as the whole stack; publish --shape squash" >&2
        exit 1 ;;
      *) echo "error: --shape must be squash (got '$SHAPE')" >&2; exit 1 ;;
    esac
  elif [ "$SHAPE_SET" -eq 1 ]; then
    echo "error: --shape applies only with --forge gerrit, where the worker publishes the change itself" >&2
    exit 1
  fi
  # A Forgejo project's pull requests are handled with tea, so the ship brief's
  # forge-CLI rule names it instead of gh-axi; every other forge keeps gh-axi.
  if [ "$FORGE" = forgejo ]; then
    FORGE_RULE_LINE="Use tea for Forgejo operations and chrome-devtools-axi for browser operations."
  else
    FORGE_RULE_LINE="Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations."
  fi
elif [ "$FORGE_SET" -eq 1 ] || [ "$SHAPE_SET" -eq 1 ]; then
  echo "error: --forge and --shape apply only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
if [ "$BASE_BRANCH_SET" -eq 1 ]; then
  if [ "$KIND" = secondmate ] || [ -z "$BASE_BRANCH" ]; then
    echo "error: --base-branch takes a branch name and applies only to ship and scout briefs" >&2
    exit 1
  fi
  fm_base_branch_valid "$BASE_BRANCH" "$MODE" "$FORGE" "fm-brief.sh --base-branch" || exit 1
fi
if [ "$KIND" != ship ]; then
  [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || {
    echo "error: --upstream-consent applies only to ship briefs; a scout publishes nothing and a charter is not a delivery contract" >&2
    exit 1
  }
  [ "$PROJECT_DIR_SET" -eq 0 ] || {
    echo "error: --project applies only to ship briefs" >&2
    exit 1
  }
fi
if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
  [ -n "$UPSTREAM_CONSENT" ] || {
    echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2
    exit 1
  }
  fm_role_scope_valid "$UPSTREAM_CONSENT" || {
    echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
    exit 1
  }
  UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT")
fi
RECONCILED_SOURCE_SHA256=
if [ "$RECONCILED_SOURCE_COUNT" -gt 0 ]; then
  [ "$RECONCILED_SOURCE_COUNT" -eq 1 ] || {
    echo "error: --reconciled-source was given $RECONCILED_SOURCE_COUNT times; pass exactly one declaration" >&2
    exit 1
  }
  [ "$KIND" = ship ] && [ "$MODE" = local-only ] && [ "$BASE_BRANCH_SET" -eq 0 ] || {
    echo "error: --reconciled-source applies only to a local-only ship brief without --base-branch" >&2
    exit 1
  }
  [ -f "$RECONCILED_SOURCE" ] || {
    echo "error: --reconciled-source declaration $RECONCILED_SOURCE is not a readable file" >&2
    exit 1
  }
  RECONCILED_SOURCE_SHA256=$(shasum -a 256 <"$RECONCILED_SOURCE" | awk '{print $1}')
  case $RECONCILED_SOURCE_SHA256 in
  [0-9a-f]*) [ "${#RECONCILED_SOURCE_SHA256}" -eq 64 ] || { echo "error: could not hash $RECONCILED_SOURCE" >&2; exit 1; } ;;
  *) echo "error: could not hash $RECONCILED_SOURCE" >&2; exit 1 ;;
  esac
fi
ID=${POS[0]}
# Self-repository pre-gate for a publishing ship brief: detectable only when
# --project was passed, so the check runs here only then. bin/fm-spawn.sh
# repeats it at launch with the resolved project path.
if [ "$KIND" = ship ] && [ "$MODE" != local-only ] && [ "$PROJECT_DIR_SET" -eq 1 ]; then
  [ -n "$PROJECT_DIR" ] || {
    echo "error: --project requires a non-empty directory" >&2
    exit 1
  }
  gate_rc=0
  fm_role_gate_self_publish "$FM_HOME" "$CONFIG" "$PROJECT_DIR" "$FM_ROOT" "$UPSTREAM_CONSENT" "$MODE" || gate_rc=$?
  case $gate_rc in
    0 | 2) ;;
    *)
      echo "error: $FM_ROLE_PUB_DENIAL" >&2
      [ "$FM_ROLE_PUB_NEEDS_GRANT" != 1 ] || echo "error: to let this home publish to $FM_ROLE_PUB_TARGET, write 'maintainer $FM_ROLE_PUB_TARGET' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent $FM_ROLE_PUB_TARGET for this one task with the captain's explicit approval" >&2
      exit 1
      ;;
  esac
fi
BRANCH="$BRANCH_PREFIX$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
  exit 1
fi
printf -v BRANCH_Q '%q' "$BRANCH"

# A review brief names the record of the reviewed work by the absolute path of
# that task's durable brief, so the reviewer never has to locate or guess it.
# The record is checked here, before anything is written, and again by the
# dispatch verdict in bin/fm-dod-lib.sh, which owns what a sound line is.
if [ "$REVIEW_OF_SET" -eq 1 ]; then
  if [ "$KIND" != scout ]; then
    echo "error: --review-of applies only to scout briefs; an independent review delivers a report, not a PR, so scaffold it with --scout" >&2
    exit 1
  fi
  if [ "$REVIEW_OF" != none ]; then
    if [ -z "$REVIEW_OF" ] || ! git check-ref-format --branch "fm/$REVIEW_OF" >/dev/null 2>&1; then
      echo "error: --review-of takes a task id of this home or none (got '$REVIEW_OF')" >&2
      exit 1
    fi
    REVIEW_RECORD="$DATA/$REVIEW_OF/brief.md"
    if [ ! -f "$REVIEW_RECORD" ] || [ ! -r "$REVIEW_RECORD" ]; then
      echo "error: --review-of: no brief for task $REVIEW_OF at $REVIEW_RECORD; pass the id of a task whose brief exists in this home, or none when the reviewed work has no task record" >&2
      exit 1
    fi
    if [ -z "$(tr -d '[:space:]' < "$REVIEW_RECORD")" ]; then
      echo "error: --review-of: the brief for task $REVIEW_OF is empty: $REVIEW_RECORD; a review grades against that record, so it cannot be blank" >&2
      exit 1
    fi
  fi
fi

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

# The optional home-local include is read before anything is written, so an
# unusable file never leaves a partial scaffold behind.
BRIEF_INCLUDE_FILE="$CONFIG/brief-include.md"
BRIEF_INCLUDE_BODY=
if [ "$KIND" != secondmate ] && { [ -e "$BRIEF_INCLUDE_FILE" ] || [ -L "$BRIEF_INCLUDE_FILE" ]; }; then
  { [ -f "$BRIEF_INCLUDE_FILE" ] && BRIEF_INCLUDE_BODY=$(cat "$BRIEF_INCLUDE_FILE" 2>/dev/null); } || {
    echo "error: $BRIEF_INCLUDE_FILE must be a readable regular file" >&2
    exit 1
  }
  if printf '%s\n' "$BRIEF_INCLUDE_BODY" | grep -q '^Delivery contract: mode='; then
    echo "error: $BRIEF_INCLUDE_FILE must not carry a 'Delivery contract: mode=' line; the delivery mode is a per-task --mode decision" >&2
    exit 1
  fi
  [ -n "$(printf '%s' "$BRIEF_INCLUDE_BODY" | tr -d '[:space:]')" ] || BRIEF_INCLUDE_BODY=
fi

# Write the task contract template unless the task already has a contract:
# one written with the define-done-and-grading skill before the brief is kept.
write_contract_template() {
  [ ! -e "$CONTRACT" ] || return 0
  fm_contract_template "$BRIEF" > "$CONTRACT"
}

# Append the include as the last section of a ship or scout scaffold.
append_brief_include() {
  [ -n "$BRIEF_INCLUDE_BODY" ] || return 0
  printf '\n%s\n%s\n%s\n' \
    '# Home brief additions' \
    "These are this home's standing additions; every other section of this brief takes precedence over anything here that conflicts." \
    "$BRIEF_INCLUDE_BODY" >> "$BRIEF"
}

BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

ASK_USER_BLOCK=
if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
  ASK_USER_BLOCK=$(fm_ask_user_escalation_block "$DATA" "$ID")
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")
# The worker's status command: the sanctioned capped append always carries the
# line (bin/fm-status-append.sh owns the size bound, and
# docs/configuration.md "Status log size bounds" the reason), then the opt-in fleet
# ledger (docs/fleet-ledger.md) records it at once, costing one file test when the
# flag is absent. A host without that flag, such as a remote second mate's, runs only
# the append; the watcher capture is the backstop. A refused append (exit 75) skips
# the ledger and says why on stderr.
STATUS_APPEND="$(shell_quote "$FM_ROOT/bin/fm-status-append.sh") $STATUS_FILE \"{state} [at=<epoch>]: {one short line}\" && { [ ! -e $(shell_quote "$CONFIG/fleet-ledger") ] || $(shell_quote "$FM_ROOT/bin/fm-fleet-ledger.sh") appended $(shell_quote "$CONFIG") $STATUS_FILE >/dev/null 2>&1 || true; }"
INBOX_DIR=$(shell_quote "$STATE/$ID.inbox")

# The receive-and-ack half of the steering-inbox contract, included in every
# scaffold kind. The record format, doorbell line, and re-ring ladder are
# owned by bin/fm-task-inbox-lib.sh. The doorbell names the inbox as
# "$FM_TASK_INBOX", which bin/fm-spawn.sh exports into every launch; the full
# path here remains the fallback for a worker launched without that export.
# The doorbell itself is self-describing, so this section is reinforcement
# for the natural-checkpoint habit, not the only carrier of the instruction.
# Unless config/wait-no-turns-off (docs/configuration.md) opts out, add the
# line that a waiting worker does not poll the inbox: checkpoint checks happen during active work,
# so waiting still spends no turns.
IFS= read -r -d '' INBOX_SECTION <<EOF || true
# Firstmate instruction inbox
Firstmate steers you through durable message files in $INBOX_DIR.
When a terminal message names a record waiting there, list $INBOX_DIR/*.msg and read and act only on that announced record after earlier records have been handled, then acknowledge it by moving it: \`mv $INBOX_DIR/NNN.msg $INBOX_DIR/handled/\`. Wait for each earlier record's own doorbell before reading it. At any natural checkpoint when you are unsure, list the inbox and handle already announced records in numeric order; report any unannounced survivors to Firstmate for re-delivery rather than reading them without their doorbells.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
EOF
if [ ! -e "$CONFIG/wait-no-turns-off" ]; then
  INBOX_SECTION+="Do not poll or list the inbox while waiting; a waiting instruction rings."$'\n'
fi
INBOX_SECTION=${INBOX_SECTION%$'\n'}

# How a crewmate or scout waits. Every model turn resends the whole context, so
# a wait must cost no turns: a decision wait ends the turn, and an external
# wait sleeps in one bounded blocking shell command sized to the harness.
# Emitted unless config/wait-no-turns-off is present.
IFS= read -r -d '' WAIT_SECTION <<'EOF' || true
# Waiting
Every turn you take resends your whole context, so a wait must cost no turns.
After you append `needs-decision:` or `blocked:`, end your turn at once: do not check the inbox, the status file, or anything else, because the answer arrives as a terminal message that starts your next turn.
Wait on anything external - a pipeline gate, PR checks, a heavy-test slot - with ONE blocking shell command that returns when the state changes: `no-mistakes axi run` or `respond` with `--wait`, `gh pr checks <pr> --watch`, or `until <condition>; do sleep 30; done` for anything else.
Never spend turns on `sleep` followed by a status check, and never background a command in order to poll it.
In Claude Code that `until` loop in a single Bash call is the sanctioned foreground wait: when the harness refuses a sleep-then-check command and points you at backgrounding instead, reissue the wait as the loop rather than accepting the background.
Bound that command by what your harness lets one command run: in Pi pass the bash tool a `timeout` of at most 2700 seconds, because Pi sets none by default; in Claude Code pass the Bash tool its maximum `timeout` of 600000 ms, because its default is 2 minutes; in Codex keep waiting on a still-running command with empty `write_stdin` polls of up to 300000 ms; elsewhere pass your shell tool its largest timeout and assume at most 10 minutes.
Give any `--wait` a duration a little under that bound.
When the bound passes with nothing changed, run the same blocking command again, with no status check in between.
Long lint and test commands still run in the background under the measured-command instructions above; reattaching to such a job with one blocking read is waiting, not polling, and this waiting mode does not override their progress-based lifetime.
When that bound or a tool's own read wait passes, the still-running job has not failed: reattach to it, never stop because of it, and never arm a guessed deadline as a substitute for observing completion.
The one exception is `respond`: it sent its answer before it began waiting, so reattach with `no-mistakes axi run --wait` instead, and never send the same `respond` again, because it would answer whichever gate parks next without you reading it.
A wait your shell can watch this way needs no `paused:` line, except your own pipeline run, a long foreground command, or your own validation round, which you declare once just before its blocking hold: append `paused:` once just before its first blocking command, then stay in the command, and never append it again as you reissue that command.
EOF
WAIT_SECTION=${WAIT_SECTION%$'\n'}
WAIT_BLOCK=
if [ ! -e "$CONFIG/wait-no-turns-off" ]; then
  WAIT_BLOCK="$WAIT_SECTION"$'\n\n'
fi

if [ "$KIND" = secondmate ]; then
CHILD_RESULT_NOTE=
if [ -e "$CONFIG/reply-child-state" ]; then
  IFS= read -r -d '' CHILD_RESULT_NOTE <<'EOF' || true
When this home also has `config/reply-child-state` and the request concerns one of your child tasks, run `bin/fm-secondmate-report.sh --task <child> <verb> <corr_id> <note>` with `--task <child>` before the verb, never after the note: it appends the child's current `bin/fm-crew-state.sh` verdict, and the main firstmate reads the overall result from that verdict, never from your verb, so a reply without it reads unknown.
EOF
fi
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# The captain and the parent channel
Nobody reads this chat: the captain and the main firstmate see only what is appended to $STATUS_FILE, and a captain-facing sentence that is not appended there has not been sent.
That file is your parent channel, and in this home it IS the captain: every sentence you would say to the captain, and every outcome the local AGENTS.md tells a firstmate to bring to the captain, is one appended line there, never chat.
Your own machinery publishes the durable facts about your crew's work for you (\`bin/fm-parent-channel-lib.sh\`): a child's terminal done or failed line with its note and PR on every supervision poll, a PR-ready line when you register a PR, a task you hold for the captain and its answer, a merge, and a child's final line at cleanup all reach the parent channel from the scripts that record them, whether or not you append anything.
What only you can append is judgement: the answer to a marked request below, a recommendation or caveat on a delivered outcome, a blocker or failure of your own, and anything else you would otherwise say to the captain.
A call the main firstmate owns is never held: append it as a \`needs-decision\` line for the main firstmate and keep working where you can, and the work continues on its answer.
\`bin/fm-captain-hold.sh hold\` is only for a real boundary that needs the captain's own words; use its \`--help\` for the required boundary and if-no fields, and here also say \`--owner captain\`; only the captain's words release it.
When the card carries a \`Recommendation:\`, also pass \`--recommendation <exact-answer-text>\`: the exact answer value that choosing that option sends (typed words, or for a keyed or Slack answer the option's answer value, never its number and never its display label: \`1. Approve the charge (approve)\` gives \`approve\`); an answer equal to it after trimming surrounding whitespace records the wait as a delay mistake.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh <verb> <corr_id> <note>\` appends that correlated line to the parent channel itself - do not pass a status path, and do not write a hand path under this home.
${CHILD_RESULT_NOTE}If the helper is missing, append the same correlated line with \`$FM_ROOT/bin/fm-status-append.sh\`; never hand-write a \`printf\` or a loop into a status file, because an unbounded append can fill the disk.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`captain-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.
A request arriving through the instruction inbox below follows the same marker and reply rules.

$INBOX_SECTION

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`$STATUS_APPEND\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own, naming when it clears with \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) when you know; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, work ready for review, or work you landed.
Work you landed includes a merge you performed yourself under standing merge authority and one the captain merged on the forge: under that authority nothing is ever \"ready for review\", so a landed merge that goes unreported reaches the captain as silence.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>] [at=<epoch>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked [at=<epoch>]: {why}\` or \`failed [at=<epoch>]: {why}\` to the main status file and stop.
EOF
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

REPO=${POS[1]}
# Store one location fact, never a second caller-supplied project id. The
# resolver validates this location against the registry before routing.
DISPATCH_PROJECT=$(python3 "$SCRIPT_DIR/fm-dispatch-project.py" scaffold "$FM_HOME" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "$REPO") || exit 1

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$FM_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'A named non-`default` session plus an explicit `--session <name>` Herdr option on every call is the required local isolation so tests never touch the live default session.' \
'' \
'For tmux-based lab primaries, `bin/fm-lab-home.sh` owns the short private socket directory; do not place `TMUX_TMPDIR` under the lab home or worktree.' \
'Use `LAB_HOME_HELPER='"$(shell_quote "$FM_ROOT/bin/fm-lab-home.sh")"'`, then `LAB_TMUX_DIR=$("$LAB_HOME_HELPER" tmux-dir "$FM_HOME")` and launch tmux with `TMUX_TMPDIR="$LAB_TMUX_DIR"`.' \
'Your single EXIT cleanup trap must kill only the server addressed through that `TMUX_TMPDIR`, call `"$LAB_HOME_HELPER" teardown "$FM_HOME"`, and call the Herdr teardown below; do not install a second trap that replaces either cleanup.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install the combined EXIT cleanup before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper supplies the required `--session "$HERDR_LAB_SESSION"` as a Herdr option, before any `--` delimiter; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records the live default session before provisioning and verifies the identical fleet state after teardown.' \
'   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The captain fleet uses the running `default` session.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

CONTRACT="$DATA/$ID/contract.md"
DOD_TASK=$(fm_task_contract_section "$CONTRACT")

REVIEW_RECORD_LINE=
if [ "$REVIEW_OF_SET" -eq 1 ]; then
  if [ "$REVIEW_OF" = none ]; then REVIEW_RECORD_LINE="Reviewed task record: none"
  else REVIEW_RECORD_LINE="Reviewed task record: $REVIEW_RECORD"; fi
  REVIEW_RECORD_LINE=$REVIEW_RECORD_LINE$'\n'
fi

DESIGN_GATES_META=
[ "$GUARD_DESIGN_SET" -eq 0 ] || DESIGN_GATES_META="${DESIGN_GATES_META}${DESIGN_GATES_META:+ }guard=$GUARD_DESIGN_SCOPE"
[ "$EVAL_DESIGN_SET" -eq 0 ] || DESIGN_GATES_META="${DESIGN_GATES_META}${DESIGN_GATES_META:+ }eval=$EVAL_DESIGN_SCOPE"
[ "$HOOK_DESIGN_SET" -eq 0 ] || DESIGN_GATES_META="${DESIGN_GATES_META}${DESIGN_GATES_META:+ }hook=$HOOK_DESIGN_SCOPE"
DESIGN_GATES_LINE=
[ -z "$DESIGN_GATES_META" ] || DESIGN_GATES_LINE="Design gates: $DESIGN_GATES_META"$'\n\n'

IFS= read -r -d '' TASK_SECTION <<EOF || true
# Task
## Captain's intent
{TASK}

## Firstmate spec
${REVIEW_RECORD_LINE}{FIRSTMATE_SPEC}

${DESIGN_GATES_LINE}Egress needs: []

### Out of scope
EOF
TASK_SECTION=${TASK_SECTION%$'\n'}

# One shared string keeps the ship and scout infrastructure rule identical.
# Rule 2 governs file edits, so it does not prohibit pool administration.
# The secondmate charter deliberately omits this rule because a secondmate
# legitimately allocates and returns slots for crewmates in its own home.
IFS= read -r -d '' SHARED_INFRA_RULE <<'EOF' || true
7. Never administer infrastructure that every lane shares. Two things are shared:
   - The `no-mistakes` daemon - one instance serving every lane/home, so stopping, restarting, or
     updating it kills other lanes' in-flight pipeline runs; only firstmate manages the daemon.
     Before you append `blocked:` about the pipeline, run `no-mistakes daemon status` and
     `no-mistakes axi status`. If the daemon socket refuses connections or is missing, append
     `blocked [at=<epoch>]: {the daemon error}` and stop even when the local run record still says running or
     fixing, because that record can be stale after the daemon exits. A run record failed with a
     daemon error is also a real block.
     Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
     going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
     the daemon accepts `respond` immediately and runs the round in the background, so a killed or
     timed-out call was only waiting for a read while the run kept working.
   - The worktree pool your own worktree came from, and the repository every lane's worktree
     shares. Never create, remove, return, prune, move, or reassign a worktree or pool slot, and
     never write into a sibling slot's directory. Rule 2 does not cover this: removing a worktree
     is administration rather than an edit outside your directory, and it lands on lanes that are
     running right now. The act is the rule and commands are only examples of it - `treehouse`
     get/return/remove/prune, the equivalent operations on any other worktree provider or runtime
     backend, and `git worktree add|remove|move|prune`. A slot that looks unused is not evidence
     that it is free, and returning your own worktree is firstmate's job at cleanup, not yours.
   The task copy is the isolation: do not create a second worktree inside it; a project flow requiring its own task worktree must create it outside the slot.
   If you genuinely need a second checkout, another slot, or the daemon touched, append
   `blocked [at=<epoch>]: {what you need}` and stop; firstmate arranges it.
EOF
SHARED_INFRA_RULE=${SHARED_INFRA_RULE%$'\n'}

# One shared string keeps the ship and scout process-budget rule identical.
# The kernel counts the user's whole process table, so one runaway scratch tree
# starves every lane; bin/fm-proc-budget.sh owns the budget, this is the one
# line that reaches ad-hoc scripts no runner wraps.
SHARED_PROC_BUDGET_RULE="9. Run any shim, lab, or measurement script through \`$(shell_quote "$FM_ROOT/bin/fm-proc-budget.sh") -- <command...>\`: a runaway process tree then stops at its own limit instead of starving every lane of fork. When the task requires a memory stop, use \`$(shell_quote "$FM_ROOT/bin/fm-proc-budget.sh") --memory-kib <limit-in-KiB> -- <command...>\` (see the wrapper header for supported hosts and failure statuses)."

if [ -n "$BASE_BRANCH" ]; then
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean copy of its base branch.
Base branch: $BASE_BRANCH"
else
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch."
fi

# Private services outlive the worker that started them: a launchd agent
# survives reboots and restarts its daemon after every kill, so teardown cannot
# prove custody of what it leaves running (fm-teardown.sh Fix 3 is the backstop,
# this rule is the first line). Shared by the ship and scout scaffolds only; a
# secondmate charter has its own lifecycle.
IFS= read -r -d '' PRIVATE_SERVICE_RULE <<'EOF' || true
8. Stop every private service you start. A private service is any daemon, server, or watcher that
   only your task needs, including a `no-mistakes` home whose `NO_MISTAKES_HOME` sits inside your
   worktree: that home installs its own launchd agent that keeps running and restarts after a kill
   or a reboot. Before you append a `__PAUSED_VERB__`, `blocked`, `needs-decision`, `done`, or `failed`
   line that ends your turn, stop each one and name it in that status line. Stop a launchd agent
   with `launchctl bootout gui/$(id -u)/<label>` once its `--root` is confirmed to be inside your
   worktree. Never use `no-mistakes daemon stop` for this: it stops the shared daemon (rule 7).
EOF
PRIVATE_SERVICE_RULE=${PRIVATE_SERVICE_RULE%$'\n'}
PRIVATE_SERVICE_RULE=${PRIVATE_SERVICE_RULE//__PAUSED_VERB__/$PAUSED_VERB}

# Explicit task markers avoid depending on the library's name/project/path
# heuristics; bin/fm-task-docker-lib.sh owns attribution. FM_TASK_ID is exported
# by bin/fm-spawn.sh.
IFS= read -r -d '' DOCKER_MARKER_RULE <<'EOF' || true
10. Mark every Docker object you start with your task id, so teardown removes it with your task:
   pass `--label fm.task=$FM_TASK_ID` to `docker run`, `docker create`, `docker network create`, and
   `docker volume create`. In Compose, add `fm.task: ${FM_TASK_ID}` to every service's labels and to
   the labels of every declared network and volume. Use `docker compose -p "$FM_TASK_ID"` only when
   the exact task id is a valid Compose project name: lowercase letters, digits, hyphens and
   underscores, starting with a lowercase letter or digit. Do not substitute a task-id prefix.
   For Supabase, use an isolated task-local `supabase/config.toml` with `project_id` set to the exact
   task id, then run `supabase start` from that task-local project. Never edit or start the shared
   project's Supabase configuration; configure the project id in the file, not a command-line flag.
   A container with no task marker, no name starting with your task id (followed by - or _), and no
   Compose project in your worktree cannot be attributed to you and outlives your task. Remove what
   you finish with as you go; teardown only catches what is left, and never touches another task's stacks.
EOF
DOCKER_MARKER_RULE=${DOCKER_MARKER_RULE%$'\n'}
DOCKER_MARKER_RULE+="
   Start the stack through \`$(shell_quote "$FM_ROOT/bin/fm-stack-start.sh") -- <start command...>\`, which refuses with exit 75 while the disk holds less than the free-disk floor; on 75 free space on the volume and start again, never loop on it."

# Shared execution-order and anti-drift rules for ship and scout crewmates.
IFS= read -r -d '' SHARED_EXECUTION_ORDER_RULES <<'EOF' || true
11. Tracer bullet first: complete the core deliverable and verify one end-to-end case before adding multi-case harnesses, extra review passes, or auxiliary tooling.
12. Reset the plan on a steering redirect rather than patching rules onto superseded steps.
EOF
SHARED_EXECUTION_ORDER_RULES=${SHARED_EXECUTION_ORDER_RULES%$'\n'}

if [ "$KIND" = scout ]; then
if "$SCRIPT_DIR/fm-bootstrap.sh" lavish-compatible >/dev/null 2>&1; then
  LAVISH_LINE='If your deliverable is a visual artifact the captain will review and iterate on, use the lavish-axi rule: arm your board with bin/fm-procevent-lavish.sh arm <artifact.html> --for <task-id>; never run lavish-axi poll yourself. Re-arm with the reply after each nonterminal round to acknowledge it, route the board feedback through your steering inbox, write needs-decision [key=board-review] with the live board URL when the captain owes a decision, and stop at session_ended or an empty End without re-arming - acknowledge that final round with bin/fm-procevent.sh handled <source-id> <sequence> to conclude and retire your board.'
else
  LAVISH_LINE='Lavish is unavailable (lavish-axi is missing or below its supported version floor), so deliver your findings as a text report without Lavish, even for a visual deliverable.'
fi
cat > "$BRIEF" <<EOF
$DISPATCH_PROJECT

You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

$TASK_SECTION

$HERDR_SECTION

# Setup
$SETUP_BASE
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`$STATUS_APPEND\`
   States: working, needs-decision, blocked, spec-conflict, $PAUSED_VERB, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
$CREWMATE_PAUSE_INSTRUCTIONS
5. If you hit the same non-timeout prerequisite obstacle twice, append \`blocked [at=<epoch>]: {why}\` and stop; firstmate will help.
   Timeout and elapsed-read events follow the measured-command instructions above, not this stop rule.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. Firstmate will reply with the decision.
   Report readiness while any choice or blocker key remains open through its keyed \`needs-decision\` or \`blocked\` line, including the report path and inventory. Never follow it with \`done:\` or \`failed:\`: terminal scout status retires open keys in the existing fold.
   Firstmate owns the durable hold/transfer or exact-key resolution. Its reply normally records that action; when an operational blocker or wait clears WITHOUT a firstmate reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
$SHARED_INFRA_RULE
$PRIVATE_SERVICE_RULE
$SHARED_PROC_BUDGET_RULE
$DOCKER_MARKER_RULE
$SHARED_EXECUTION_ORDER_RULES

$WAIT_BLOCK$INBOX_SECTION

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
$LAVISH_LINE
Before reporting the findings ready, read \`$FM_ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md\` and inventory the whole report and any visual review for genuine unresolved captain choices. Include each choice and its options in the report, or explicitly state that none remain; route any unresolved choice or operational blocker through the existing keyed status protocol.
Do not invoke the captain-hold mutation commands or write protected task metadata from this worker. Send the report path and complete semantic inventory to the supervising firstmate through the status protocol.
When the report and inventory are ready and no choice or blocker keys remain open, append \`done [at=<epoch>]: report ready at $DATA/$ID/report.md; {one-line conclusion and inventory}\` to the status file and stop. This is a report-ready signal for owner review, not self-certified task completion. Otherwise send the report path and inventory in the still-open keyed status and stop without a terminal status.
The supervising firstmate must review the complete report and visual surface, register any genuine captain calls through the existing hold path, and reconcile operational keys through their existing owner before attesting. The firstmate, in the authoritative \`FM_HOME\`, must run \`bin/fm-captain-hold.sh complete $ID <captain-held-task-id>...\`, or \`bin/fm-captain-hold.sh complete $ID --none\` only when its reviewed inventory is empty. This normal completion gate remains mandatory before treating the investigation as complete or tearing it down.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.

$DOD_TASK
EOF
append_brief_include
write_contract_template
echo "scaffolded: $BRIEF (scout; replace {TASK} and {FIRSTMATE_SPEC}, and write the task contract $CONTRACT with the define-done-and-grading skill)"
exit 0
fi

# Ship task: shape Setup / Rule 1 by this task's explicit delivery mode, validated
# above, and render the Definition of done from its single owner, bin/fm-dod-lib.sh,
# which bin/fm-promote.sh renders too so a promoted scout receives the same contract.
# The block opens with the fixed "Delivery contract: mode=<mode>" line that
# bin/fm-spawn.sh checks against its own explicit --mode and the project's
# registered forge before launching.
SETUP2=""
if [ "$ROLE" = builder ]; then
  SETUP2=$'\n\nWorker role: builder\nYour macOS write-confinement profile denies writes, renames, and deletes under `tests/`, `vernant_engine/tests/`, `specs/`, `.github/`, and `scripts/ci/` while keeping `tests/` and `specs/` readable. Implement only in production source paths.'
elif [ "$ROLE" = spec ]; then
  SETUP2=$'\n\nWorker role: spec\nYour macOS write-confinement profile denies writes, renames, and deletes under `src/`, `vernant_engine/` (outside `vernant_engine/tests/`), `.github/`, and `scripts/ci/`. Author specifications and tests only.'
fi
RULE1=$(fm_ship_rule_one "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH") || exit 1
DOD=$(fm_dod_block "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH" "$UPSTREAM_CONSENT" "$BRIEF" "$RECONCILED_SOURCE_SHA256") || exit 1
DOD_TASK=$(fm_task_contract_section "$CONTRACT" ship)

DESIGN_GATE_BLOCK=
if [ "$GUARD_DESIGN_SCOPE" = strict ] || [ "$EVAL_DESIGN_SCOPE" = strict ] || [ "$HOOK_DESIGN_SCOPE" = strict ]; then
  DESIGN_GATE_BLOCK=$'## Design-gate pre-code and evidence contract\n'
  DESIGN_GATE_BLOCK+="Declared scopes: ${DESIGN_GATES_META}."$'\n'
  # shellcheck disable=SC2016  # Backticks are literal Markdown instructions for the reading worker.
  DESIGN_GATE_BLOCK+='Before any edit or commit, complete the pre-code plan (`design.md`, `case-plan.md`, `case-plan.json`, `case-plan.sha256` and for Row 2 `eval-plan.json`, `eval-plan.sha256`) and obtain supervisor-minted pre-code attestation (`bin/fm-guard-readiness.py run-pre-code-check`, never forge `pre-code-check.md` or `state/<id>.pre-code-seal.json`).'$'\n'
  if [ "$EVAL_DESIGN_SCOPE" = strict ]; then
    # shellcheck disable=SC2016  # Backticks are literal Markdown instructions for the reading worker.
    DESIGN_GATE_BLOCK+='Row 2 (`eval-design`) held-out cases, answer key, rubric, and calibration assets reside under supervisor-protected `config/eval-custody/<eval_id>/` (read-denied to the worker); request supervisor `bin/fm-guard-readiness.py run-eval` to produce `state/<id>.eval-runner-receipt.json` before verification with canonical `check_evidence.py`.'$'\n'
  fi
  if [ "$HOOK_DESIGN_SCOPE" = strict ]; then
    # shellcheck disable=SC2016  # Backticks are literal Markdown instructions for the reading worker.
    DESIGN_GATE_BLOCK+='Row 3 (`hook-design`) requires `hook_surface` (harness, event interception surface, registration, role, timeout_disposition, and `failure_mode_cases` across all five categories mapped to `criteria_trace`) in `case-plan.json`.'$'\n'
  fi
  DESIGN_GATE_BLOCK+=$'\n'
fi

cat > "$BRIEF" <<EOF
$DISPATCH_PROJECT

You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

$TASK_SECTION

$HERDR_SECTION

# Setup
$SETUP_BASE

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked [at=<epoch>]: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. First action: create your branch: \`git checkout -b $BRANCH_Q --\`
   You already sit in a pool slot, which is itself a worktree. Do not create a second tree with \`scripts/git-stability/start_task_worktree.py\` from inside this slot; that nested worktree has no owner.
   If a Vernant rule or guard demands a lifecycle manifest, or reports \`manifest_exists\` on a reused slot, do not create a second tree and do not wait without a route. Append exactly one blocked line: \`blocked [at=<epoch>] [key=slot-manifest]: firstmate, which route should this slot use - run the existing-slot provisioner, retire or replace the manifest, or accept the existing one?\` and stop. Never run start_task_worktree.py from this slot.$SETUP2

# Rules
$RULE1
2. Keep project edits inside this worktree; keep proof and scratch output outside it, under \`$DATA/$ID/\` or a temporary directory.
   Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
   Leave the worktree clean before reporting done.
3. $FORGE_RULE_LINE
4. Report status by appending one line:
   \`$STATUS_APPEND\`
   States: working, needs-decision, blocked, spec-conflict, $PAUSED_VERB, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
$CREWMATE_PAUSE_INSTRUCTIONS
5. If you hit the same non-timeout prerequisite obstacle twice, append \`blocked [at=<epoch>]: {why}\` and stop; firstmate will help.
   Timeout and elapsed-read events follow the measured-command instructions above, not this stop rule.
6. If a decision belongs above the implementation worker (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. Firstmate will reply with the decision.
   If specifications under \`/specs\` and tests under \`/tests\` appear contradictory, never work around the conflict or mark \`done:\`; append \`spec-conflict [at=<epoch>] [key=<slug>]: <minimal reproducer input trace>\` and stop until firstmate resolves it.
$ASK_USER_BLOCK
   Keep each unresolved choice or blocker on its keyed \`needs-decision\` or \`blocked\` status, including any ready-work pointer. Never follow it with \`done:\` or \`failed:\`: terminal ship status retires open keys in the existing fold.
   Firstmate owns the durable hold/transfer or exact-key resolution. Its reply normally records that action; when an operational blocker or wait clears WITHOUT a firstmate reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume. Report terminal completion only after the pending keys and the selected delivery gates are settled.
$SHARED_INFRA_RULE
$PRIVATE_SERVICE_RULE
$SHARED_PROC_BUDGET_RULE
$DOCKER_MARKER_RULE
$SHARED_EXECUTION_ORDER_RULES

$WAIT_BLOCK$INBOX_SECTION

# Project memory
A project's \`AGENTS.md\` or \`CLAUDE.md\` is loaded into every agent session in that project, so edit it only to correct information that is factually wrong - including information your own change made wrong - and never to add knowledge because it is missing.
A correction edits only the wrong text: do not run \`$FM_ROOT/bin/fm-ensure-agents-md.sh\`, create either file, or add sections, headings, or pointers alongside it.

$DESIGN_GATE_BLOCK$DOD

$DOD_TASK
EOF
append_brief_include
write_contract_template
SHIP_TODO="replace {TASK} and {FIRSTMATE_SPEC}, and write the task contract $CONTRACT with the define-done-and-grading skill"
if [ "$FORGE" = none ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE; $SHIP_TODO)"
elif [ "$FORGE" = gerrit ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE forge=$FORGE shape=$SHAPE; $SHIP_TODO)"
else
  echo "scaffolded: $BRIEF (ship, mode=$MODE forge=$FORGE; $SHIP_TODO)"
fi
