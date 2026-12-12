#!/usr/bin/env bash
# Single owner of a ship task's mode-specific "Definition of done" block and of
# the named-head reachability gate that accepts a ship `done:` claim.
# Sourced by bin/fm-brief.sh, which renders it into a generated ship brief, and by
# bin/fm-promote.sh, which renders it into the ship instructions a promoted scout
# receives. Both paths must hand the worker the same contract: a promoted
# no-mistakes worker that never received the ask-user escalation rule or the
# `--yes` ban is the exact delivery hole this single owner exists to close.
# fm_dod_block <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>] [<consent>] [<brief>] [<reconciled-source-sha256>]
# prints the block on stdout with no trailing blank line. The caller validates the
# mode; an unknown mode is refused rather than silently rendered as the pipeline
# contract.
# The optional third argument is the task's full ship-branch name (a project's
# registered prefix may replace the legacy `fm/` one); it defaults to `fm/<task-id>`
# and is the immutable task branch rendered in every delivery contract.
# The optional fifth argument is the task's base branch from bin/fm-brief.sh
# --base-branch; empty means the repository default. A named base is the branch
# the worker starts from, never pushes to, and targets with its pull request, and
# fm_base_branch_valid refuses it where no pull request carries the work.
# The optional sixth argument is the task's recorded upstream consent for a
# firstmate-repository contribution (bin/fm-role-lib.sh owns the boundary): a
# captain-approved <host>/<owner>/<repo> publication scope for this one task,
# rendered as an `upstream-consent=<scope>` suffix token on the Delivery
# contract line so brief, spawn record, and worker instructions agree.
# The seventh argument is the durable task brief whose PR size budget the
# no-mistakes preflight checks; it is required for mode=no-mistakes, which
# refuses to render without it, and unused by the other modes.
# Callers of the gate are bin/fm-crew-state.sh (current-state done),
# bin/fm-pr-check.sh (PR registration), and bin/fm-inactive-reconcile.sh
# (secondmate ledger-first publish of a child done). A ship `done:` is not
# accepted while the named head exists only in the worker's disposable copy.
# Only PR registration, including the merge-time re-record bin/fm-pr-merge.sh
# makes through it, refreshes remote-tracking refs before it refuses
# (fm_dod_named_head_reachable_outside_worktree); the other callers read the
# refs as that refresh left them.
# The check tests that head, not whether some branch moved. In no-mistakes
# mode the pre-validation `done: {summary}` is the pipeline handoff and is
# not gated; only the later CI-ready `done: PR <url> checks green` is, or on a
# Gerrit project the later `done: PR <change url> published for review`. The
# named head is the worker copy's HEAD, except that a done naming the task's
# recorded pr= passes when the forge holds that head: a forge-reported
# pr_head= in no-mistakes mode, or a recorded merge
# (state/<id>.pr-poll-merge-notified). A push to Gerrit's refs/for/ leaves no
# ref a fetch can see, so a done naming a Gerrit change skips the remote-tracking
# reachability test entirely: it passes when that change is already the task's
# recorded pr=, which bin/fm-pr-check.sh writes only after this gate accepted it
# at arming, and otherwise only when forge reads are enabled and a live read shows
# the change's current patch set carrying the worker copy's HEAD tree.
# FM_CREW_STATE_NO_FORGE=1 keeps locally recorded proof and refuses an unrecorded
# Gerrit publication before any live completion query: a recorded Gerrit pr= lets a
# done pass without a forge read, while a no-mistakes done still owes the custody
# check below. Callers must not treat that refusal as working or completed.
# Ordinary forge-backed proof is unchanged when unset.
# A published-for-review report whose URL is not a canonical Gerrit change is refused outright. A squash is a new commit on the
# server's base, so the tree rather than the commit is what names the published
# content. In no-mistakes mode that live read is preceded by
# fm_dod_nm_custody_returned: a copy that publishes before recovering the
# pipeline's fix commits agrees with its own unfixed patch set, so the copy must
# also hold the result of a passed run. These live reads are the one check at the ready
# decision; a later rebase or patch set on the server does not revoke an armed
# task's done. Teardown's landed-work test remains the complete discard gate.
# At merge time bin/fm-pr-check.sh asks fm_dod_task_owns_several_prs first: a
# task that owns several PRs is judged on the head the forge reports for the PR
# the merge call names, not on the worker copy's HEAD, which rests on another
# PR or a local tip there; a single-PR task and a ready claim are not.
# The block opens with the fixed machine-readable "Delivery contract: mode=<mode>"
# line that bin/fm-spawn.sh checks a ship brief against; a forge=gerrit block
# appends " forge=gerrit shape=squash" to that line and a forge=forgejo block
# appends " forge=forgejo". The "Ship branch: <branch>"
# line under it is machine-readable the same way: bin/fm-spawn.sh refuses a ship
# whose spawn-selected branch disagrees with it.
# forge is none|gerrit|forgejo and defaults to none; bin/fm-project-mode.sh's
# header owns what the registry binding means, and this file owns what each
# forge changes for a WORKER (docs/gerrit-forge-integration.md is the gerrit
# design). In the Definition of done, forgejo changes only the CLI a direct-PR
# worker opens its pull request with: tea instead of gh-axi. A forge composes with
# the two modes that publish and is refused on local-only, which publishes
# nothing. On gerrit the worker publishes one squashed change with
# `gerrit-axi publish --squash` instead of opening a pull request: direct-PR does
# that straight away, and no-mistakes first runs the pipeline with its three
# forge-facing steps skipped and recovers the pipeline's own fix commits into its
# branch, because a passed run whose fixes stayed in the gate looks exactly like
# one whose fixes arrived and publishing it ships the unfixed code. Either mode's
# ready report is `done: PR <change url> published for review`; under
# no-mistakes a `note:` line listing each pipeline finding and its fix comes
# first, because the squash's description never shows the fix commits. A stack of
# changes is refused until it can be watched by its membership pinned when its
# watch is armed, because the merge poll watches one change. No contract here
# lets a worker submit, vote on, or abandon a change.
# The two PR-based blocks require a non-draft pull request before the done
# report, read back from the forge; a lane that deliberately holds a draft
# declares a paused wait instead. bin/fm-pr-check.sh refuses to arm merge
# monitoring on a draft through the same reading bin/fm-pr-merge.sh uses.
# This file is the one owner of what no-mistakes receives as intent: the task's
# adopted acceptance contract, the file the brief's `contract=` line names,
# passed as `--intent-file` (fm_nm_preflight_block, fm_nm_driving_block, and the
# launch-time fm_brief_intent_overlay naming the exact path bin/fm-spawn.sh
# pinned, or, for a relaunched or promoted task that predates contracts, the captain's words
# as `--intent` with no plan). Neither `## Firstmate spec` nor the worker's own
# tradeoffs reach it; a changed ask needs an amended contract.
# Author the `## Captain's intent` subsection body as the actual words, without
# adding speaker labels or direct address: the heading supplies provenance and
# the contract author reads it as the request. A legacy mixed Task instead
# marks each captain line with `[captain] `; the selector returns its words, not
# that metadata prefix. That selector skips fenced blocks and indented examples
# like the heading reader, so a quoted `Captain:` sample is never authorized
# intent. Previously stored speaker labels remain readable for compatibility only.
# Never scrub literal examples or other content the captain actually supplied.
# bin/fm-brief.sh scaffolds those two `# Task` subsections; bin/fm-spawn.sh and
# bin/fm-promote.sh refuse leftover `{TASK}` / `{FIRSTMATE_SPEC}` placeholders
# and a `## Captain's intent` line opening with a Captain label or address
# through the helpers below.
# Executable interface: bash bin/fm-dod-lib.sh --pr-size-budget [<brief>]
# prints a brief's declared PR size budget for bin/fm-prepush-check.sh.
# CRLF briefs and contracts are accepted; NUL-bearing input is refused by path.
# Every heredoc here stays outside a command substitution: `VAR=$(cat <<EOF ...)`
# breaks parsing of the whole file on Bash 3.2 (tests/fm-brief.test.sh).
# fm_brief_worker_role owns the ship/scout role scope. bin/fm-spawn.sh is its one
# emitter, supplying it first in every ship/scout launch brief and never to a
# secondmate charter. It names the one task-owned steering inbox without
# relaxing isolation from every other home's endpoint namespace. Like
# fm_brief_intent_overlay it is a distinctly titled launch section that states
# its own precedence, so a brief or project instruction that authors a
# conflicting role is superseded rather than duplicated.
# The code root argument is the Firstmate checkout that holds
# .agents/skills/firstmate-coding-guidelines/SKILL.md. A worker in a Firstmate
# worktree loads that skill by name from its own checkout. A worker whose
# session does not register the skill, such as one in another project's
# worktree, cannot, so the role also names the file as the fallback to read;
# the Claude launch grants the skills directory that holds it.
# The task-specific half of a ship or scout brief's completion contract is its
# acceptance contract: fm_task_contract_section prints the
# "## Definition Of Done (task)" section bin/fm-brief.sh ends the brief with,
# naming the contract on a `contract=` line, and fm_contract_template prints the
# template bin/fm-brief.sh writes at data/<task-id>/contract.md when the task has
# none yet. The contract owner's block below owns what a consumable contract is.
# fm_brief_dispatch_problems is the single dispatch verdict over the brief: it
# prints every unfinished Task body, review record problem, PR size budget
# problem and contract problem in one pass, so a half-finished brief costs one
# refusal instead of one round trip per problem. bin/fm-spawn.sh prints that
# list as one refusal with the repair, and bin/fm-promote.sh calls it with the
# task-only scope it already enforced. A relaunch re-checks only the Task
# bodies, because the contract was accepted and pinned at the fresh spawn.
# fm_ship_rule_one owns the mode-specific first ship safety rule shared by an
# ordinary ship brief and the durable contract written during scout promotion.
# It takes the same optional forge and base arguments as fm_dod_block, because
# both the publication path and its target determine where a worker may push.

# shellcheck source=bin/fm-pr-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-classify-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-brief-heading-lib.sh"

fm_sha256_file() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  else
    return 1
  fi
}

fm_brief_worker_role() {  # <state-dir> <task-id> <code-root>
  local state=$1 task_id=$2 root=$3
  cat <<'EOF'
# Current worker role contract
You are a crewmate: an autonomous worker agent managed by firstmate.
This section establishes your current identity before every project or task instruction below and supersedes any conflicting role identity in those instructions.
Do the assigned work yourself and report only to firstmate; do not adopt a firstmate or secondmate supervisor identity, delegate the task, run fleet supervision, or address the captain.
EOF
  printf "Your steering inbox is \`%s/%s.inbox\`; this exact path belongs to your current task even when it is outside the worktree or under the supervising firstmate home, so read and acknowledge its messages as individually announced by native launch or inbox doorbells and do not reject it as another home's state.\n" "$state" "$task_id"
  cat <<'EOF'
Never inspect or change any other home's endpoint namespace; this authorization is limited to the exact task paths named by this brief.
When this task works on Firstmate itself, the repository root `AGENTS.md` (also imported by `CLAUDE.md`) is project content and the supervisor contract for the firstmate managing you: follow this brief instead of that supervisor contract.
Project instructions still govern the work wherever they do not conflict with this worker identity, including `CONTRIBUTING.md` and `firstmate-coding-guidelines` for Firstmate changes.
EOF
  printf "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`%s/.agents/skills/firstmate-coding-guidelines/SKILL.md\` instead.\n" "$root"
  cat <<'EOF'
When assigned an independent review, grade the reviewed work against its own adopted record, never against your assignment's contract, which covers only your review deliverable.
Before you read, run, or judge the work, open the file your brief's `Reviewed task record:` line names, and the acceptance contract pinned on the `contract=` line of that task's `state/<id>.meta` record, else the one its brief's `contract=` line names (an older record holds its criteria itself or in the file its `DoD file:` line names); grade against those criteria and that record's stated intent and exclusions. For a task promoted from a scout, its `# Current ship Firstmate spec` governs where they conflict.
When the line reads `Reviewed task record: none`, the work has no task record and your own contract carries the criteria.
If the record or its criteria cannot be opened, or your assignment names neither a record nor `none`, your whole report is that gap and what firstmate must supply.
EOF
}

# Launch-only scope override; the original instructions remain recovery context
# rather than execution authority, including their Setup and Definition of done.
fm_brief_reconciliation_role() {
  cat <<'EOF'

# Current reconciliation-only recovery contract
This section supersedes every instruction below that would advance the task, including Setup, progress notes, validation, and Definition of done.
You are recovering an exited instruction owner, not resuming implementation.
The original task instructions below are historical context only until the lock-owning main Firstmate clears recovery with `fm-control <task-id> authorize-continuation` after reconciling the real hold and dependency state.
Read and acknowledge the task-owned instruction inbox's individually announced records in numeric order, wait for unannounced records' own doorbells, reconcile the preserved local files, commits, prior results, and outstanding decisions, then report the factual outcome and wait.
Do not edit project files, create a branch or commit, run implementation or validation, start or respond to no-mistakes, push, open or merge a PR, clear a dependency, or lift a hold.
A relaunch, a restored agent, an older progress note, and a dependency becoming green are not clearance.
If any inbox instruction would advance blocked work or conflicts with a real hold, report that conflict to firstmate without executing it.
Only that explicit metadata clearance followed by a new firstmate continuation instruction can end this recovery-only scope; message text alone is not clearance.

# Preserved task context - not execution authority
EOF
}

# Closed-set gate shared by every forge-aware renderer and bin/fm-brief.sh, so a
# caller cannot reach a half-rendered contract. local-only is refused rather than
# rendered with an inert annotation: it publishes nothing, and its landing
# fast-forwards local main with content the review server has never seen.
fm_forge_valid_for_mode() {  # <forge> <mode> <caller>
  local forge=$1 mode=$2 caller=$3
  case "$forge" in
    none|gerrit|forgejo) ;;
    *)
      echo "error: $caller: unknown forge '$forge' (expected none, gerrit, or forgejo)" >&2
      return 1 ;;
  esac
  if [ "$forge" != none ] && [ "$mode" = local-only ]; then
    echo "error: $caller: forge=$forge cannot ship mode=local-only - that mode publishes nothing, so a forge has no meaning there, and its landing would fast-forward local main with content the review server has never seen; ship no-mistakes or direct-PR, which publish through the forge" >&2
    return 1
  fi
  return 0
}

# A task's optional base branch replaces the repository default as the branch
# its copy starts from and its pull request targets. bin/fm-brief.sh records it
# as a "Base branch: <name>" line under the brief's `# Setup` heading,
# bin/fm-spawn.sh takes it as --base-branch, refuses a brief whose Base branch
# lines (fm_brief_base_branches) disagree, and records base_branch= in the task
# metadata, and every later consumer reads that metadata field. It is
# refused on local-only, whose landing fast-forwards local main, and on a Gerrit
# forge, whose publish path targets the change's own branch.
fm_base_branch_valid() {  # <base> <mode> <forge> <caller>
  local base=$1 mode=$2 forge=$3 caller=$4
  [ -n "$base" ] || return 0
  if [ "${base#-}" != "$base" ] || ! git check-ref-format --branch "$base" >/dev/null 2>&1; then
    echo "error: $caller: base branch '$base' is not a valid git branch name" >&2
    return 1
  fi
  if [ "$mode" = local-only ]; then
    echo "error: $caller: a base branch cannot ship mode=local-only, whose landing fast-forwards local main; ship no-mistakes or direct-PR, which open a pull request against the base" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a base branch is not supported on forge=$forge" >&2
    return 1
  fi
  return 0
}

# Print the value of every "Base branch: <name>" line that directly follows the
# base-variant Setup sentence bin/fm-brief.sh writes; return 1 when there is
# none. Any other "Base branch:" line is prose and ignored.
fm_brief_base_branches() {  # <brief>
  awk '
    { sub(/\r$/, "") }
    setup && sub(/^Base branch: /, "") { print; n++ }
    { setup = /^You are in a disposable git worktree of .*, at a detached HEAD on a clean copy of its base branch\.$/ }
    END { exit !n }
  ' "$1"
}

fm_ship_rule_one() {  # <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-}
  local branch=${3:-fm/$id} target='the default branch'
  fm_forge_valid_for_mode "$forge" "$mode" fm_ship_rule_one || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_ship_rule_one || return 1
  [ -z "$base" ] || target="the base branch \`$base\` or the default branch"
  if [ "$forge" = gerrit ]; then
    printf '%s\n' "1. Never push with git and never create a change except through the one \`gerrit-axi publish --squash\` your Definition of done names. Never run \`gerrit-axi submit\`, never vote or review a change by any path, including \`gerrit review\` or a label option on a push, and never abandon one: a human reviewer approves and submits it on the server."
    return 0
  fi
  case "$mode" in
    direct-PR|pr|no-mistakes)
      printf '%s\n' "1. Never push to $target (push only your \`$branch\` branch). Never merge a PR."
      ;;
    local-only)
      printf '%s\n' "1. Never push to any remote and never open a PR. Work only on your \`$branch\` branch; firstmate handles the merge into local \`main\`."
      ;;
    *)
      echo "error: fm_ship_rule_one: unknown delivery mode '$mode'" >&2
      return 1
      ;;
  esac
}


# The task Definition Of Done section a ship or scout brief ends with. It names
# the task's acceptance contract.
FM_TASK_DOD_SECTION_TITLE='## Definition Of Done (task)'

# The task's acceptance contract. A ship or scout brief names it on one unfenced
# column-0 `contract=<absolute path>` line inside its task Definition Of Done
# section; bin/fm-brief.sh scaffolds the line and a template at
# data/<task-id>/contract.md. The contract is written with the
# define-done-and-grading skill, whose check_contract.py stays the author's
# tool: Firstmate neither copies nor calls it. A fresh spawn consumes exactly
# three facts from the file, read as that validator reads them, and refuses a
# contract missing any: every criterion card (`- **<ID>** <outcome>
# *(mandatory|supporting)*` under `## Definition Of Done`, its header possibly
# wrapped onto lines indented two to four spaces) has a tier, no ID repeats, and
# `## Contract Review` records an Exit line that is not `pending` (the last one
# counts, as in the validator's export stage). Any other top-level bullet there is
# refused as a criterion with neither, except the labelled framing bullets
# (`- Problem: ...`) under `### User Outcome Achieved` ahead of the first card. Fenced blocks are skipped, and a
# level-2 heading's trailing parenthetical is ignored. Nothing else in the
# contract is read, so a format change in the skill breaks this parser's tests,
# which is the intended signal. The accepted file is pinned in the task record
# as `contract=<path>@<sha256>` (bin/fm-spawn.sh), and a no-mistakes ship hands
# it to the pipeline as `--intent-file`.

# The task Definition Of Done section bin/fm-brief.sh ends a ship or scout brief
# with: the contract= line.
fm_task_contract_section() {  # <contract> [ship]
  printf '%s\n' "$FM_TASK_DOD_SECTION_TITLE" "contract=$1"
  cat <<'EOF'
This task is graded against the acceptance contract named on the `contract=` line above.
Read it before you start: its `## Definition Of Done` and `## How You're Graded` sections are the task's acceptance criteria, and you do not edit it.
EOF
}

# The contract template bin/fm-brief.sh writes when the task has none yet. It is
# not consumable: it names no criterion and its Exit is pending, so a fresh spawn
# refuses it until the contract is written and reviewed with the skill.
fm_contract_template() {  # <brief>
  cat <<EOF
# Acceptance contract

Write this contract with the define-done-and-grading skill before dispatch: its REQUEST is the \`## Captain's intent\` of $1 and its CONTEXT is the rest of that brief.
Replace this template; the skill's own check is the author's tool.
A fresh spawn reads only each criterion's ID and tier and the Contract Review Exit line.

## Definition Of Done

### User Outcome Achieved

- Problem:
- Required change:
- Scope: the brief's \`### Out of scope\` list is outside this task.

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

## Contract Review
- Revision: template
- Reviewer: none
- Exit and basis: pending - the contract has not been written or reviewed
- Budget: no budget supplied
EOF
}

# Print every reason the contract file cannot be consumed and return 0; return
# 1 and print nothing when it carries all three facts and passes
# check_contract.py --stage export.
fm_contract_problems() {  # <contract> [repo-root] [logical-path]
  local contract=$1 repo_root=${2:-} logical_path=${3:-} out checker dod_root export_out
  local -a check_args
  if [ ! -f "$contract" ] || [ ! -r "$contract" ]; then
    printf 'contract %s is not a readable file\n' "$contract"
    return 0
  fi
  if fm_brief_file_problem "$contract" >/dev/null; then
    printf 'contract %s holds NUL bytes; write it as text\n' "$contract"
    return 0
  fi
  if [ -z "$(tr -d '[:space:]' < "$contract")" ]; then
    printf 'contract %s is empty\n' "$contract"
    return 0
  fi
  out=$(awk -v path="$contract" 'BEGIN { base = -1 }
    function finish_card(   id) {
      if (card == "") return
      if (card ~ /^-[ \t]+\*\*[A-Za-z][A-Za-z0-9_-]*\*\*([ \t]|$)/) {
        id = card
        sub(/^-[ \t]+\*\*/, "", id)
        sub(/\*\*.*$/, "", id)
        cards++
        if (!tiered(card))
          printf "contract %s: criterion %s has no tier; end its header with *(mandatory)* or *(supporting)*\n", path, id
        if (seen[id]++ == 1)
          printf "contract %s: criterion ID %s is duplicated; give each criterion its own ID\n", path, id
      } else if (tiered(card)) {
        cards++
        printf "contract %s: criterion \"%s\" has no ID; write its header as `- **<ID>** <outcome> *(mandatory)*`\n", path, card
      } else if (cards || group != "User Outcome Achieved" ||
                 !match(card, /^-[ \t]+(\*\*)?[A-Za-z][A-Za-z \/-]*(\*\*)?:/) || RLENGTH > 40) {
        printf "contract %s: bullet \"%s\" has no ID or tier; write each criterion as `- **<ID>** <outcome> *(mandatory)*`\n", path, card
      }
      card = ""
    }
    function tiered(text) {
      return text ~ /[ \t]\*\((mandatory|supporting)([;,][ \t]*[^)]+)?\)\*[ \t]*$/
    }
    {
      sub(/\r$/, "")
      raw = $0
      stripped = raw
      sub(/^ +/, "", stripped)
      was_blank = prev_blank
      prev_blank = (raw ~ /^[ \t]*$/)
      if (length(raw) - length(stripped) <= 3 && stripped ~ /^(```|~~~)/) {
        ch = substr(stripped, 1, 1)
        rest = stripped
        sub(ch == "`" ? "^`+" : "^~+", "", rest)
        run = length(stripped) - length(rest)
        gsub(/^[ \t]+|[ \t]+$/, "", rest)
        if (!fenced) {
          fenced = 1; fence_ch = ch; fence_len = run
          if (raw == stripped) { finish_card(); base = -1 }
          next
        }
        if (ch == fence_ch && run >= fence_len && rest == "") { fenced = 0; next }
      }
      if (fenced) next
      before = prev
      prev = raw
      if (raw ~ /^ ? ? ?=+[ \t]*$/ && before ~ /^ ? ? ?[^ \t]/ && before !~ /^ ? ? ?#+([ \t]|$)/ && before !~ /^[ \t]*([-*+]|[0-9]+[.)])[ \t]/) {
        finish_card()
        group = ""; base = -1
        section = ""
        next
      }
    }
    /^ ? ? ?#[ \t]+/ {
      finish_card()
      group = ""; base = -1
      section = ""
      next
    }
    /^ ? ? ?##[ \t]+/ {
      finish_card()
      group = ""; base = -1
      name = $0
      sub(/^ *##[ \t]+/, "", name)
      sub(/[ \t]+$/, "", name)
      sub(/[ \t]*\([^)]*\)[ \t]*$/, "", name)
      section = name
      next
    }
    section == "Definition Of Done" {
      match($0, /^ */)
      ind = RLENGTH
      body = substr($0, ind + 1)
      if (card != "") {
        if (!tiered(card) && body != "" && ind >= base + 2 && ind <= base + 4 && body !~ /^[-*+][ \t]/) {
          line = body
          gsub(/[ \t]+$/, "", line)
          card = card " " line
          next
        }
        finish_card()
      }
      if ($0 ~ /^ ? ? ?###[ \t]+/) {
        group = $0
        sub(/^ *###[ \t]+/, "", group)
        sub(/[ \t]+$/, "", group)
        base = -1
        next
      }
      if (ind <= 3 && body ~ /^[-*+][ \t]/ && (base < 0 || ind < base + 2)) {
        card = body
        sub(/[ \t]+$/, "", card)
        base = ind
      } else if (was_blank && body != "" && body !~ /^[-*+][ \t]/ && ind < base + 2) {
        base = -1
      }
      next
    }
    section == "Contract Review" && tolower($0) ~ /^-[ \t]+\*?\*?exit([ \t]+and[ \t]+basis)?\*?\*?:/ {
      value = $0
      sub(/^[^:]*:/, "", value)
      exits++
      exit_value = value
    }
    END {
      finish_card()
      if (!cards) printf "contract %s: no criterion under ## Definition Of Done; write each as `- **<ID>** <outcome> *(mandatory)*`\n", path
      if (!exits) {
        printf "contract %s: no Exit line under ## Contract Review; record the contract review outcome\n", path
      } else {
        gsub(/[*`]/, "", exit_value)
        gsub(/^[ \t]+|[ \t]+$/, "", exit_value)
        if (exit_value == "")
          printf "contract %s: its Exit is empty; record the contract review outcome\n", path
        else if (tolower(exit_value) ~ /^pending([ \t]*(—|--|-|:|;|\().*)?$/)
          printf "contract %s: its Exit is pending; finish the contract review before dispatch\n", path
      }
    }' "$contract") || {
    printf 'contract %s: unable to read it\n' "$contract"
    return 0
  }
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  dod_root=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P) || dod_root=
  checker=${dod_root:+$dod_root/skills/define-done-and-grading/scripts/check_contract.py}
  if [ -z "$checker" ] || [ ! -f "$checker" ] || [ ! -r "$checker" ]; then
    printf 'contract %s: check_contract.py is missing or unreadable (%s)\n' "$contract" "${checker:-unset}"
    return 0
  fi
  check_args=("$checker" "$contract" --stage export)
  if [ -n "$repo_root" ]; then
    check_args+=(--repo-root "$repo_root")
  fi
  if [ -n "$logical_path" ]; then
    check_args+=(--logical-path "$logical_path")
  fi
  export_out=$(python3 "${check_args[@]}" 2>&1) && return 1
  if [ -n "$export_out" ]; then
    printf 'contract %s: check_contract.py --stage export failed:\n%s\n' "$contract" "$export_out"
  else
    printf 'contract %s: check_contract.py --stage export failed\n' "$contract"
  fi
  return 0
}

# Print `<tier> <stage> <id>` for every Definition Of Done item in <text>
# (tiered/contract `- **<ID>** ... *(mandatory|supporting)*` cards or legacy
# `<ID> Source: ...` items). Returns 0 when at least one item was read with no
# problems, 1 when no item and no problem were found, and 2 when any item or
# parse reported a problem (printing problems to stderr).
fm_dod_item_ids() {  # <text> <inline|file>
  local out line found=1 problem=0 rc=0
  out=$(printf '%s\n' "$1" | awk -v idre=1 '
    function flush_tiered(   t, m) {
      if (t_id == "") return
      t = t_tier
      if (t == "") {
        printf "ERR\tcanonical item %s needs exactly one mandatory or supporting tier\n", t_id
        n_errs++
        t_id = ""; t_tier = ""; t_stage = "now"; t_stage_seen = 0
        return
      }
      printf "ITEM\t%s\t%s\t%s\n", t, t_stage, t_id
      n_items++
      t_id = ""; t_tier = ""; t_stage = "now"; t_stage_seen = 0
    }
    function flush_legacy(   st, n, rest) {
      if (l_id == "") return
      st = "now"
      if (l_body ~ /(^|[ \t])Stage:[ \t]*/) {
        rest = l_body
        sub(/^.*(^|[ \t])Stage:[ \t]*/, "", rest)
        sub(/[ \t]*(\.[ \t]*$|$)/, "", rest)
        if (rest ~ /^after-merge([ \t.]|$)/) {
          sub(/^after-merge[ \t.]*/, "", rest)
          if (rest == "" || rest ~ /^(Source|Expected|Verify|Edge\/negative|Evidence place|Authority):/) {
            st = "after-merge"
          } else {
            printf "ERR\tlegacy item %s has invalid Stage value\n", l_id
            n_errs++
          }
        } else {
          printf "ERR\tlegacy item %s has invalid Stage value\n", l_id
          n_errs++
        }
      }
      if (l_body !~ /Source:/ || l_body !~ /Expected:/ || l_body !~ /Verify:/ || l_body !~ /Edge\/negative:/ || l_body !~ /Evidence place:/ || l_body !~ /Authority:/) {
        printf "ERR\tlegacy item %s is missing a required field\n", l_id
        n_errs++
      }
      printf "ITEM\tmandatory\t%s\t%s\n", st, l_id
      n_items++
      l_id = ""; l_body = ""
    }
    function flush_all() { flush_tiered(); flush_legacy() }
    BEGIN { in_dod = 1; saw_h2 = 0 }
    {
      sub(/\r$/, "")
      raw = $0
      stripped = raw
      sub(/^ +/, "", stripped)
      if (length(raw) - length(stripped) <= 3 && stripped ~ /^(```|~~~)/) {
        ch = substr(stripped, 1, 1)
        rest = stripped
        sub(ch == "`" ? "^`+" : "^~+", "", rest)
        run = length(stripped) - length(rest)
        gsub(/^[ \t]+|[ \t]+$/, "", rest)
        if (!fenced) { fenced = 1; fence_ch = ch; fence_len = run; next }
        if (ch == fence_ch && run >= fence_len && rest == "") { fenced = 0; next }
      }
      if (fenced) next
      if (raw ~ /^ ? ? ?#[ \t]+/) {
        flush_all()
        if (saw_h2) in_dod = 0
        next
      }
      if (raw ~ /^ ? ? ?##[ \t]+/) {
        flush_all()
        name = raw
        sub(/^ *##[ \t]+/, "", name)
        sub(/[ \t]+$/, "", name)
        sub(/[ \t]*\([^)]*\)[ \t]*$/, "", name)
        saw_h2 = 1
        in_dod = (name == "Definition Of Done")
        next
      }
      if (!in_dod) next
      # Tiered / contract card: - **ID** ...
      if (raw ~ /^ ? ? ?-[ \t]+\*\*[A-Za-z][A-Za-z0-9_-]*\*\*([ \t]|$)/) {
        flush_all()
        id = raw
        sub(/^ *-[ \t]+\*\*/, "", id)
        sub(/\*\*.*$/, "", id)
        t_id = id; t_tier = ""; t_stage = "now"; t_stage_seen = 0
        if (raw ~ /\*\((mandatory|supporting)\)\*/) {
          m = raw
          sub(/^.*\*\(/, "", m); sub(/\)\*.*$/, "", m)
          if (m == "mandatory" || m == "supporting") t_tier = m
        }
        next
      }
      if (t_id != "") {
        if (raw ~ /^[ \t]+-[ \t]+Stage:/) {
          sv = raw
          sub(/^[ \t]+-[ \t]+Stage:[ \t]*/, "", sv)
          sub(/[ \t]+$/, "", sv)
          if (t_stage_seen++) {
            printf "ERR\tcanonical item %s repeats Stage\n", t_id
            n_errs++
          } else if (sv == "after-merge") {
            t_stage = "after-merge"
          } else {
            printf "ERR\tcanonical item %s has invalid Stage: %s\n", t_id, sv
            n_errs++
          }
          next
        }
        if (t_tier == "" && raw ~ /^[ \t]+[^-*+]/ && raw ~ /\*\((mandatory|supporting)\)\*/) {
          m = raw
          sub(/^.*\*\(/, "", m); sub(/\)\*.*$/, "", m)
          if (m == "mandatory" || m == "supporting") t_tier = m
          next
        }
        if (raw ~ /^[ \t]+/ || raw ~ /^[ \t]*$/) next
        flush_tiered()
      }
      # Legacy annotated header: ID <annotation> Source: ...
      if (raw ~ /^[ \t]*(-[ \t]+)?[A-Za-z][A-Za-z0-9_-]*[ \t]+(\*\([^)]+\)\*|[A-Za-z0-9_-]+)[ \t]+Source:/) {
        flush_all()
        tmp = raw
        sub(/^[ \t]*(-[ \t]+)?/, "", tmp)
        id = tmp
        sub(/[ \t].*$/, "", id)
        ann = tmp
        sub(/^[A-Za-z][A-Za-z0-9_-]*[ \t]+/, "", ann)
        sub(/[ \t]+Source:.*$/, "", ann)
        printf "ERR\tmandatory item %s has %s between its id and Source:, so it cannot be read\n", id, ann
        n_errs++
        next
      }
      # Legacy item: [ - ] ID Source: ...
      if (raw ~ /^[ \t]*(-[ \t]+)?[A-Za-z][A-Za-z0-9_-]*[ \t]+Source:/) {
        flush_all()
        id = raw
        sub(/^[ \t]*(-[ \t]+)?/, "", id)
        sub(/[ \t].*$/, "", id)
        l_id = id
        l_body = raw
        next
      }
      if (l_id != "") {
        if (raw ~ /^[ \t]*$/) { flush_legacy(); next }
        l_body = l_body " " raw
        next
      }
    }
    END {
      flush_all()
      if (!n_items && !n_errs) printf "ERR\tno criterion in the shape - **<ID>** <outcome> *(mandatory)*\n"
      print "fm-dod-parse: complete"
    }
  ') || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 1 ] && [ "$out" = "fm-dod-parse: complete" ]; then
      return 1
    fi
    printf 'legacy criteria parser did not finish\n' >&2
    return 2
  fi
  while IFS=$'\t' read -r kind a b c; do
    case "$kind" in
      ITEM)
        printf '%s %s %s\n' "$a" "$b" "$c"
        found=0
        ;;
      ERR)
        printf '%s\n' "$a" >&2
        problem=1
        ;;
    esac
  done <<<"$out"
  [ "$problem" -eq 0 ] || return 2
  return "$found"
}

# Succeed when the contract resolves inside the directory, the only place the
# worker's file grant and bin/fm-pr-auto-review.py read it.
fm_contract_within() {  # <contract> <dir>
  python3 -c 'import os, sys; d, p = map(os.path.realpath, sys.argv[1:]); sys.exit(not p.startswith(os.path.join(d, "")))' "$2" "$1"
}

# Print the contract path the brief names and return 0; print the reason and
# return 1 when it names none, or 2 when its contract= lines conflict, the path
# is not absolute, or the brief cannot be read.
fm_brief_contract() {  # <brief>
  local value rc=0
  value=$(fm_brief_heading_parse "$1" "$FM_TASK_DOD_SECTION_TITLE" unfenced-body | awk '
    { sub(/\r$/, "") }
    /^contract=/ {
      sub(/^contract=/, ""); sub(/[ \t]+$/, "")
      if (n++ && $0 != v) conflict = 1
      v = $0
    }
    END {
      if (conflict) exit 3
      if (!n) exit 4
      print v
    }') || rc=$?
  case "$rc" in
    0) ;;
    3) printf 'contract: conflicting contract= lines in %s; name one adopted contract\n' "$FM_TASK_DOD_SECTION_TITLE"; return 2 ;;
    4) printf 'contract: %s names no contract=<absolute path>; write the task contract with the define-done-and-grading skill and name it there\n' "$FM_TASK_DOD_SECTION_TITLE"; return 1 ;;
    *) printf 'contract: unable to read %s\n' "$1"; return 2 ;;
  esac
  case "$value" in
    /*) printf '%s\n' "$value" ;;
    *) printf 'contract: invalid contract=%s; it requires an absolute path\n' "$value"; return 2 ;;
  esac
}

# Print every reason a ship or scout brief cannot be dispatched, one line per
# problem, and return 0 when at least one exists; return 1 when none does.
# Covers, in the order an operator fills them, unfenced standalone {TASK} and
# {FIRSTMATE_SPEC} lines in their respective Task subsections,
# a `Reviewed task record:` line that is not an absolute path or `none`, that
# disagrees with a second such line, or that names a missing, unreadable, or
# empty file (fm_brief_review_record_problem owns what a sound line is),
# and the task contract: a missing, conflicting or relative contract= line
# (fm_brief_contract) or a contract missing one of the three facts
# (fm_contract_problems). Every contract problem line starts with `contract`.
# A third argument names the task's own data directory and refuses a contract
# that resolves outside it, the only place the worker's file grant and
# bin/fm-pr-auto-review.py read one.
# The optional second argument `task-only` stops after the two Task bodies,
# which is the scope a relaunch and scout promotion re-check: the contract was
# accepted at the fresh spawn.
fm_brief_dispatch_problems() {  # <brief> [task-only|ship] [task-data-dir] [repo-root]
  local brief=$1 scope=${2:-all} data=${3:-} repo_root=${4:-} intent spec contract more problems=1
  [ -f "$brief" ] || return 1
  if more=$(fm_brief_file_problem "$brief"); then
    printf '%s\n' "$more"
    return 0
  fi
  intent=$(fm_brief_heading_parse - "## Captain's intent" unfenced-body <<<"## Captain's intent
$(fm_brief_task_heading_body "$brief" "## Captain's intent")")
  spec=$(fm_brief_heading_parse - "## Firstmate spec" unfenced-body <<<"## Firstmate spec
$(fm_brief_task_heading_body "$brief" "## Firstmate spec")")
  if printf '%s\n' "$intent" | grep -Eq '^[[:space:]]*\{TASK\}[[:space:]]*$'; then
    printf '%s\n' "## Captain's intent still holds {TASK}"
    problems=0
  fi
  if printf '%s\n' "$spec" | grep -Eq '^[[:space:]]*\{FIRSTMATE_SPEC\}[[:space:]]*$'; then
    printf '%s\n' "## Firstmate spec still holds {FIRSTMATE_SPEC}"
    problems=0
  fi
  [ "$scope" != task-only ] || return "$problems"
  if more=$(fm_brief_review_record_problem "$brief"); then
    printf '%s\n' "$more"
    problems=0
  fi
  if contract=$(fm_brief_contract "$brief"); then
    if [ -n "$data" ] && ! fm_contract_within "$contract" "$data"; then
      printf 'contract %s is outside the task directory %s, the only place the worker and PR review can read it; keep it under that directory\n' "$contract" "$data"
      problems=0
    fi
    if more=$(fm_contract_problems "$contract" "$repo_root"); then
      printf '%s\n' "$more"
      problems=0
    fi
  else
    printf '%s\n' "$contract"
    problems=0
  fi
  return "$problems"
}

# A brief that assigns an independent review names the record of the reviewed
# work's adopted Definition Of Done and grading on one unfenced
# `Reviewed task record:` line inside # Task, where bin/fm-brief.sh --review-of
# writes it: an absolute path that opens to a nonempty file, or `none` when the
# reviewed work has no task record and the brief's own contract carries the
# criteria. This check turns the common case, a record Firstmate meant to name,
# into a refusal at dispatch instead of a review that cannot begin. It does not
# detect a review brief written without the line: only the scaffolded line is
# checked.
# Print every reason the line cannot be trusted and return 0 when one exists;
# return 1 and print nothing when the line is sound or absent.
fm_brief_review_record_problem() {  # <brief>
  local value rc=0
  value=$(fm_brief_heading_parse - "# Task" unfenced-body <<<"# Task
$(fm_brief_heading_body "$1" "# Task")" | awk '
    /^[ \t]*Reviewed task record:/ {
      n++
      v = $0
      sub(/^[ \t]*Reviewed task record:[ \t]*/, "", v)
      sub(/[ \t]+$/, "", v)
      if (n == 1) first = v
      else if (v != first) conflict = 1
      next
    }
    END {
      if (conflict) { print "conflicting Reviewed task record lines; name one adopted record or none"; exit 0 }
      if (!n || first == "none") exit 1
      if (first !~ /^\//) { printf "invalid Reviewed task record: %s; it requires an absolute path or none\n", first; exit 0 }
      print first
      exit 2
    }') || rc=$?
  case "$rc" in
    0) printf '%s\n' "$value"; return 0 ;;
    1) return 1 ;;
    2)
      if [ ! -f "$value" ] || [ ! -r "$value" ]; then
        printf 'Reviewed task record %s is not a readable file\n' "$value"
        return 0
      fi
      if [ -z "$(tr -d '[:space:]' < "$value")" ]; then
        printf 'Reviewed task record %s is empty\n' "$value"
        return 0
      fi
      return 1
      ;;
    *) printf 'unable to inspect the reviewed task record in %s (exit %s)\n' "$1" "$rc"; return 0 ;;
  esac
}

# The value of a sound `Reviewed task record:` line: a path, or `none`. Prints
# nothing for a brief that carries no such line; returns 1 while the line has a
# problem, so a caller never reads a value the dispatch verdict would refuse.
fm_brief_review_record() {  # <brief>
  if fm_brief_review_record_problem "$1" >/dev/null; then return 1; fi
  fm_brief_heading_parse - "# Task" unfenced-body <<<"# Task
$(fm_brief_heading_body "$1" "# Task")" \
    | awk '/^[ \t]*Reviewed task record:/ { sub(/^[ \t]*Reviewed task record:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; exit }'
}

# The intent section a no-mistakes ship receives at launch or promotion: the
# exact contract path bin/fm-spawn.sh accepted and pinned, passed as
# --intent-file. The launch overlay adds the preflight rendered against the base
# branch the spawn resolved; promotion's delivery contract already carries it.
# An empty contract is a task dispatched before contracts, relaunched or
# promoted: the section keeps the captain's words as --intent and retires the
# verification plan and contract file, leaving the preflight and start commands
# otherwise intact.
fm_brief_text_has_content() {  # <text>
  printf '%s\n' "$1" | grep -Evq '^ {0,3}#{1,6}([[:space:]]|$)|^[[:space:]]*$'
}

# The `## Firstmate spec` build instructions, excluding unfenced Egress needs
# metadata and its nested `### Out of scope` subsection. Neither authorization
# nor a stated `None.` substitutes for missing build instructions.
fm_brief_spec_instructions() {  # <file>
  fm_brief_task_heading_body "$1" "## Firstmate spec" | awk '
    {
      scan = $0
      sub(/^(   |  | )?/, "", scan)
      was_fenced = fenced
      if (scan ~ /^(```|~~~)/) {
        marker = substr(scan, 1, 1)
        rest = scan
        sub(marker == "`" ? "^`+" : "^~+", "", rest)
        len = length(scan) - length(rest)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = len
        } else if (marker == fence_marker && len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }
      if (!was_fenced && !fenced && $0 ~ /^Egress needs:/) next
      if (!was_fenced && !fenced && scan ~ /^#+([[:space:]]|$)/) {
        if ($0 == "### Out of scope") { skip = 1; next }
        if (match(scan, /^#+/) && RLENGTH <= 3) skip = 0
      }
    }
    !skip { print }
  '
}

# Accept the current two-subsection contract only when both bodies have content;
# briefs predating that contract remain valid when their # Task body has content.
fm_brief_task_content_valid() {  # <file>
  local file=$1 intent spec task has_intent=0 has_spec=0
  [ -f "$file" ] && [ -r "$file" ] || return 1
  fm_brief_task_heading_present "$file" "## Captain's intent" && has_intent=1
  fm_brief_task_heading_present "$file" "## Firstmate spec" && has_spec=1
  if [ "$has_intent" -eq 1 ] || [ "$has_spec" -eq 1 ]; then
    [ "$has_intent" -eq 1 ] && [ "$has_spec" -eq 1 ] || return 1
    intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
    spec=$(fm_brief_spec_instructions "$file")
    fm_brief_text_has_content "$intent" || return 1
    fm_brief_text_has_content "$spec" || return 1
    return 0
  fi
  task=$(fm_brief_heading_body "$file" "# Task")
  fm_brief_text_has_content "$task"
}

# Print the first `## Captain's intent` body line that opens with an operator
# address spelling; fail when there is none. The body is never rewritten.
fm_brief_intent_address_line() {  # <file>
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    /^[[:space:]]*(Captain('\''s (words|ask|intent))?:|Captain,)/ { print; found = 1; exit }
    END { exit !found }
  '
}

# This is a mechanical minimum, not a natural-language judgment of the ask:
# refuse no substantive lines, or only standalone path/URL/Markdown-link lines
# (optionally introduced by See, Read, or Refer to). Path-shaped tokens contain
# a slash or a filename extension. Ignore blank lines, ATX headings, fence
# delimiters and standalone HTML comments. Other prose remains the author's ask.
fm_brief_intent_ask_problem() {  # <brief>
  local intent
  if fm_brief_task_heading_present "$1" "## Captain's intent"; then
    intent=$(fm_brief_task_heading_body "$1" "## Captain's intent")
  else
    intent=$(fm_brief_marked_captain_words "$(fm_brief_heading_body "$1" '# Task')")
    # Legacy direct-PR/scout briefs may predate provenance markers.
    [ -n "$intent" ] || intent=$(fm_brief_heading_body "$1" '# Task')
  fi
  printf '%s\n' "$intent" | awk '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (comment) {
        if (!match(line, /-->/)) next
        line = substr(line, RSTART + RLENGTH)
        comment = 0
      }
      while (match(line, /<!--/)) {
        before = substr(line, 1, RSTART - 1)
        rest = substr(line, RSTART + RLENGTH)
        if (match(rest, /-->/)) line = before substr(rest, RSTART + RLENGTH)
        else { line = before; comment = 1; break }
      }
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "" || line ~ /^#+([[:space:]]|$)/) next
      if (line ~ /^(```+|~~~+)/) next
      lines++
      sub(/^[-*+] +/, "", line)
      sub(/[.!]$/, "", line)
      sub(/^([Ss]ee|[Rr]ead|[Rr]efer to)[[:space:]]+/, "", line)
      if (line ~ /^\[[^]]+\]\([^[:space:]]+\)$/) next
      gsub(/`/, "", line)
      if (line ~ /^[^[:space:]]*\/[^[:space:]]*$/ || line ~ /^[^[:space:]]+\.[[:alnum:]_-]+$/) next
      substantive = 1
    }
    END {
      if (substantive) exit 1
      if (!lines) print "no substantive ask after blank lines, headings, fence delimiters and standalone comments"
      else print "only file or report pointers, with no ask written in"
    }
  '
}

# The `nm-<run>-<step>` decision key this block mandates is load-bearing beyond
# the brief itself: the watcher binds an open `needs-decision` to the run a
# crew's current state reports by matching exactly that shape
# (wedge_wait_evidence in bin/fm-watch.sh, through
# status_has_open_needs_decision in bin/fm-classify-lib.sh), which is what buys
# a lane parked at a human-owed gate the long recheck cadence instead of a
# wedge escalation. A gate escalated under any other key still reads as a
# suspected wedge.
fm_ask_user_escalation_block() {  # <data-dir> <task-id>
  local data=$1 id=$2
  cat <<EOF
   For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to \`$data/$id/nm-<run>-findings.txt\`, then report the gate with
   \`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=$data/$id/nm-<run>-findings.txt\`
   naming every ask-user finding id from that gate. The status line only points at the file; it never restates or summarizes a finding's content.
EOF
}

fm_gerrit_publish_block() {
  cat <<EOF
Publish from this copy with \`gerrit-axi\`, never with \`git push\`:
1. Run \`git fetch origin\` so the server's branch tip is in this repository; \`gerrit-axi\` reads its base off the server and refuses when that tip is not here.
2. Run \`gerrit-axi publish --squash --json\`, adding \`--branch <b>\` only when the task names a target branch other than the server's default.
   It is one push to \`refs/for/<branch>\` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any \`Change-Id\` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a \`Change-Id\`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass \`--stack\`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: \`ok\` must be \`true\`, and the one row of its \`changes\` table is your change. Its \`url\` is the change URL; when \`url\` is null, write \`https://<host>/c/<project>/+/<change>\` from your \`origin\` remote's host and that row's \`project\` and \`change\`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append \`done [at=<epoch>]: PR {change url} published for review\` to the status file and stop. You are finished.
That \`done:\` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A \`done:\` whose URL is not the canonical \`https://<host>/c/<project>/+/<number>\` change URL is refused.
There is no pull request, no \`gh-axi\` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
EOF
}

fm_dod_block() {  # <mode> <task-id> [branch] [<forge>] [<base>] [<consent>] [<brief>] [<reconciled-source-sha256>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-} consent=${6:-} reconciled=${8:-} contract_reconciled=''
  # The eighth argument binds a local-only task to the exact reconciled-successor
  # declaration bin/fm-spawn.sh --reconciled-source judges; it exists only there.
  if [ -n "$reconciled" ]; then
    if [ "$mode" != local-only ] || [ -n "$base" ]; then
      echo "error: fm_dod_block: a reconciled-source declaration applies only to local-only without a base branch" >&2
      return 1
    fi
    contract_reconciled=" reconciled-source=$reconciled"
  fi
  case "$mode" in
    pr|no-mistakes) mode=direct-PR ;;
  esac
  local branch=${3:-fm/$id} pr_base='' base_q contract_forge='' contract_consent='' forge_cli=gh-axi draft_check closes_note closes_verify closes_read closes_edit
  fm_forge_valid_for_mode "$forge" "$mode" fm_dod_block || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_dod_block || return 1
  if [ -n "$consent" ]; then
    if [ "$mode" = local-only ]; then
      echo "error: fm_dod_block: upstream consent authorizes a publication that local-only never performs; drop it" >&2
      return 1
    fi
    contract_consent=" upstream-consent=$consent"
  fi
  # A merge through bin/fm-pr-merge.sh closes the items the merged PR body names in its one
  # closes block (bin/fm-pr-close-items.sh; bin/fm-pr-closes-lib.sh owns the block),
  # on every forge with a PR. The pipeline can rewrite the PR body after the worker's
  # commit, so the instruction names a route that re-checks the body at the end.
  closes_read="\`gh-axi pr view <number> --full\`"
  closes_edit="write the whole body, with the missing lines added, to a file and run \`gh-axi pr edit <number> --body-file <file>\`"
  draft_check="(\`gh-axi pr view <number>\` must print \`draft: no\`, where <number> is the PR number from your PR URL); if it is a draft, mark it ready with \`gh-axi pr ready <number>\`."
  if [ "$forge" = forgejo ]; then
    contract_forge=' forge=forgejo'
    closes_read="\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` (the \`body\` field)"
    closes_edit="run \`tea pulls edit <number> --repo <owner>/<repo> --description '<whole body with the missing lines added>'\`"
    forge_cli=tea
    draft_check="(\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` must show \`draft\` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as \`WIP:\`, so if it is a draft, remove that prefix with \`tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'\`."
  fi
  closes_verify="Read the PR body back with $closes_read. It must open with exactly one closes block: its first non-empty line must be the line \`<!-- firstmate-backlog-closes:begin -->\`, then only exact \`Closes-backlog-item: <item-id>\` lines, exact \`Train-member: <PR URL>\` lines (a GitHub, GitLab or Forgejo pull request URL, any repository) and empty lines, each with one space after the colon, nothing after the value and only plain printable ASCII (no tabs), then the line \`<!-- firstmate-backlog-closes:end -->\`, with the marker text \`firstmate-backlog-closes:\` on no other line of the body. If the block is missing, if it is not the first thing in the body, if any \`Closes-backlog-item:\` line is missing from it, or (for a merge train) any \`Train-member:\` line for a component that landed, or if the body holds a second block (for example one copied from your commit message), $closes_edit, then read the body again and confirm each of those lines is there, inside exactly one closes block, because a line outside the block closes nothing, and any text above the block, a quoted copy of the block, a missing end line, any other line inside the block or the marker text anywhere else makes the merge refuse the whole body: it closes nothing from it and reports every item id and pull request link it names."
  closes_note="Name the backlog items your change finishes in one closes block: the line \`<!-- firstmate-backlog-closes:begin -->\`, then \`Closes-backlog-item: $id\` and one such line for each other queued backlog item the change fixes, each exactly that form with nothing else on the line, then the line \`<!-- firstmate-backlog-closes:end -->\`. Put that block in your commit message and in the PR body, and keep exactly one closes block in the PR body. Put the block at the very top of the PR body: its begin line must be the body's first non-empty line, and each line inside it must be exactly one of those forms, one space after the colon, nothing after the value, plain printable ASCII, a \`Train-member:\` URL being a GitHub, GitLab or Forgejo pull request URL. Only the lines inside that block close anything: prose, a table or a line outside the block closes nothing. Any text above the block, a second or quoted copy of the block (even as an example in a code span, a fence or an element), or the marker text anywhere else makes the merge refuse the whole body and close nothing from it, so never write the marker text anywhere else in the body. If your PR is a merge train, add one \`Train-member: <PR URL>\` line inside the block for each component pull request that landed in it, and keep every one of them through the pipeline's body rewrite: a train body that loses its member lines closes no member item. A merge that bin/fm-pr-merge.sh confirms and records itself closes each named item (a queued, --auto or externally seen merge does not; backlog item fm-pr-close-items-queued-and-polled-merges owns that gap). The pipeline can rewrite the PR body after your commit, so as the last step before your final done, $closes_verify
"
  [ "$forge" != gerrit ] || closes_note=
  if [ -n "$base" ]; then
    printf -v base_q '%q' "$base"
    pr_base=", against the base branch \`$base\` (\`--base $base_q\`), not the repository default"
  fi
  case "$mode:$forge" in
    direct-PR:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This task ships **direct-PR** to a Gerrit review server: you publish the change yourself, without the no-mistakes pipeline.
Gerrit has no pull requests, so there is nothing to open; publishing creates the change.
The task is complete only when committed on your branch.
When it is implemented and committed, publish it.
EOF
      fm_gerrit_publish_block
      cat <<EOF
Do NOT run /no-mistakes.
EOF
      ;;
    direct-PR:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR$contract_forge$contract_consent
Ship branch: $branch
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
Before pushing, grep all callers and tests for any changed contract, signature, key, or message string so fail-fast CI is never used as a serial test-fixture finder.
Run \`bin/fm-prepush-check.sh\` (when present) and only the touched tests via the project's targeted test command (such as \`bin/fm-test-run.sh\` when present; never broad local sweeps) before pushing.
When it is implemented and committed, push your branch and open a PR with \`$forge_cli\` that is ready for review, not a draft$pr_base.
Keep the PR body <= 40 lines (put long logs or tables in a file or PR comment).
Before you report done, read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
${closes_note}Then append \`done [at=<epoch>]: PR {url}\` to the status file and stop.
That \`done:\` is accepted only when this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
On a failed PR Gate run, invoke \`bin/fm-ci-rerun.py --run-id <run-id>\` (which reruns \`--failed\` once on the same SHA ONLY for attempt-1 exit \`30\` \`CI_OUTAGE\` and refuses exit \`10\`/\`20\` or attempt \`>= 2\`, without pushing a new commit or triggering a re-review).
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      ;;
    local-only:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only$contract_reconciled
Ship branch: $branch
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`$branch\`. Do NOT push, do NOT open a PR, do NOT merge.
A \`done:\` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append \`done [at=<epoch>]: ready in branch $branch\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
      ;;
    *)
      echo "error: fm_dod_block: unknown delivery mode '$mode'" >&2
      return 1 ;;
  esac
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>, ignoring
# refs that match the optional <excluded-ref-glob>.
# --contains tests that exact commit, so a branch that moved to a different
# tip does not count.
fm_dod_ref_contains() {  # <repo> <ref-namespace> <sha> [<excluded-ref-glob>]
  local repo=$1 ns=$2 sha=$3 exclude=${4:-} refs ref
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$sha" ] || return 1
  refs=$(git -C "$repo" for-each-ref --format='%(refname)' --contains="$sha" "$ns" 2>/dev/null) || return 1
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    # shellcheck disable=SC2254 # the exclusion is a glob by contract
    [ -n "$exclude" ] && case "$ref" in $exclude) continue ;; esac
    return 0
  done <<EOF
$refs
EOF
  return 1
}

# 0 when a done: note reports the no-mistakes CI-ready PR (`PR <url> checks
# green`, with any surrounding text). bin/fm-crew-state.sh takes its CI-ready
# path on this same test, so every CI-ready line it acts on is gated.
fm_dod_note_reports_ci_ready() {  # <note>
  # A note is CI-ready only when it names a checks-green result and an actual
  # pull request reference. "PR checks green" and "PROD ... checks green" name
  # no reference, and a substring match made "PROD" read as one.
  local note=$1
  [[ $note == *"checks green"* ]] || return 1
  [[ $note =~ (^|[^[:alnum:]])PR[[:space:]]*#[0-9]+ ]] && return 0
  [[ $note =~ /pull/[0-9]+ ]] && return 0
  [[ $note =~ /merge_requests/[0-9]+ ]] && return 0
  [[ $note =~ /pulls/[0-9]+ ]] && return 0
  [[ $note =~ /c/[^[:space:]]+/\+/[0-9]+ ]] && return 0
  return 1
}

# 0 when a done: note reports a change published to a Gerrit review server
# (`PR <change url> published for review`), which is the ready report of both
# publishing modes on that forge.
fm_dod_note_reports_published_change() {  # <note>
  case "$1" in
    *PR*"published for review"*) return 0 ;;
  esac
  return 1
}

# 0 when this ship done: is one the named-head gate must accept or refuse.
# no-mistakes pre-validation done: is the pipeline handoff and is not gated.
# Empty mode is treated as no-mistakes, the unregistered-project default.
fm_dod_should_gate_ship_done() {  # <kind> <mode> <line>
  local note
  [ "$1" = ship ] || return 1
  [ "$(status_line_verb "$3")" = "done" ] || return 1
  note=$(status_line_note "$3")
  case "$2" in
    direct-PR|pr|local-only) return 0 ;;
    no-mistakes|'')
      fm_dod_note_reports_ci_ready "$note" || fm_dod_note_reports_published_change "$note" ;;
    *) return 1 ;;
  esac
}

# The PR/MR URL from a `done: PR <url>...` note, or empty.
fm_dod_pr_url_from_done_note() {  # <note>
  local note=$1 url
  case "$note" in
    PR\ https://*|PR\ http://*) ;;
    *) return 1 ;;
  esac
  url=${note#PR }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The last recorded <key>= value in <meta>, or empty.
fm_dod_meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# 0 when the forge's head for a PR is the head the done names. In no-mistakes
# mode the pipeline pushes it, possibly with commits the worker clone never
# fetched. A direct-PR worker pushes from its own copy, so its named head stays
# that copy's HEAD and a later unpushed commit is refused.
fm_dod_forge_head_is_named_head() {  # <mode>
  case "$1" in
    no-mistakes|'') return 0 ;;
  esac
  return 1
}

# 0 when <url> is the task's recorded pr= and the forge holds its head:
# bin/fm-pr-check.sh recorded the forge's pr_head= for it in no-mistakes mode,
# or the merge poll recorded it merged (<state>/<id>.pr-poll-merge-notified,
# bin/fm-pr-lib.sh). That head is stored outside the worker copy even when
# this clone never fetched it or the forge deleted its branch after a squash
# merge. A recorded Gerrit change needs neither: its pr= is written only after
# the live published-tree check accepted it.
fm_dod_recorded_pr_on_forge() {  # <state> <id> <meta> <mode> <url>
  local state=$1 id=$2 meta=$3 mode=$4 url=$5
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  [ "$(fm_dod_meta_value "$meta" pr)" = "$url" ] || return 1
  if fm_dod_forge_head_is_named_head "$mode" && [ -n "$(fm_dod_meta_value "$meta" pr_head)" ]; then
    return 0
  fi
  ( fm_pr_url_parse "$url" \
    && { [ "$FM_PR_PROVIDER" = gerrit ] \
      || fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; } )
}

# 0 when the task's own durable records name a pull request of <url>'s project
# other than <url> itself, so the task owns several PRs: its recorded pr= is
# another PR, a merge it already landed (state/<id>.pr-poll-merge-notified) is
# another PR, or a `done: PR <url>` ready report in state/<id>.status names
# another PR. The worker copy of such a task rests on one PR's head, on a local
# tip that carries several PRs' content, or on a PR already merged whose branch
# is gone, so its HEAD is not the head of the PR a merge call names;
# bin/fm-pr-check.sh judges that PR's forge head instead at merge time. Only
# positive evidence counts: absent, unreadable, or malformed records answer 1,
# and a single-PR task is judged on its copy's HEAD exactly as before.
fm_dod_task_owns_several_prs() {  # <state> <id> <meta> <url>
  # A subshell, because parsing a URL overwrites the caller's FM_PR_* identity.
  (
    state=$1 id=$2 meta=$3
    fm_pr_url_parse "$4" || exit 1
    provider=$FM_PR_PROVIDER host=$FM_PR_HOST path=$FM_PR_PATH number=$FM_PR_NUMBER
    url=$FM_PR_URL
    if [ -n "$meta" ] && [ -f "$meta" ]; then
      recorded=$(fm_dod_meta_value "$meta" pr)
      [ -z "$recorded" ] || [ "$recorded" = "$url" ] || exit 0
    fi
    fm_pr_poll_merge_marker_names_other "$state" "$id" "$provider" "$host" "$path" "$number" \
      && exit 0
    status="$state/$id.status"
    [ -f "$status" ] && [ ! -L "$status" ] || exit 1
    while IFS= read -r candidate; do
      [ -n "$candidate" ] || continue
      if fm_pr_url_parse "$candidate" \
        && [ "$FM_PR_PROVIDER" = "$provider" ] && [ "$FM_PR_HOST" = "$host" ] \
        && [ "$FM_PR_PATH" = "$path" ] && [ "$FM_PR_NUMBER" != "$number" ]; then
        exit 0
      fi
    done <<EOF
$(grep -E '^done([[:space:]]|\[|:)' "$status" 2>/dev/null \
      | grep -oE 'PR[[:space:]]+https?://[^[:space:]]+' \
      | sed -E 's/^PR[[:space:]]+//; s/[.,;:)]+$//')
EOF
    exit 1
  )
}

# 0 when <url> names a Gerrit change whose current patch set carries the tree of
# the worktree's HEAD. The revision is read live and bounded, because the server
# is the only place a refs/for/ push leaves it, and it must already be an object
# in the worktree - the publish that made it ran there - so a patch set pushed
# from elsewhere matches only once this copy holds it.
fm_dod_gerrit_change_carries_head() {  # <worktree> <url>
  local wt=$1 url=$2 revision head_tree revision_tree lib
  fm_pr_url_parse "$url" || return 1
  [ "$FM_PR_PROVIDER" = gerrit ] || return 1
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-pr-lib.sh"
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  revision=$(fm_run_timed 10 bash -c '
    . "$1"
    fm_pr_gerrit_read_revision "$2" "$3" || exit 1
    printf "%s\n" "$FM_PR_RECORD_REVISION"
  ' _ "$lib" "$FM_PR_HOST" "$FM_PR_NUMBER" 2>/dev/null) || return 1
  fm_pr_head_valid "$revision" || return 1
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || return 1
  revision_tree=$(git -C "$wt" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) || return 1
  [ -n "$head_tree" ] && [ "$head_tree" = "$revision_tree" ]
}

# Single owner of the `axi status` read used by the custody and
# completion-evidence checks. It is a read-only query to a shared daemon that can
# sit quiet while the host is busy, so it is stopped by silence (no output and no
# process-tree CPU progress for FM_DOD_NM_STALL_SECS, default the repo-wide quiet
# interval), never by a wall clock. Returns 0 with the status on stdout; 2 when
# the read went silent, which is unknown rather than a failed run (the caller
# says so, sets FM_NM_READ_STALLED so later reads in its process are unknown at
# once, and the read is tried again later); 1 when the status is unreadable.
# Refreshes <repo>'s remote-tracking refs from every remote except the local
# no-mistakes gate, which is a validation copy on this machine: fetching it
# would count work that no real remote holds. When <project> is given, its
# remotes are refreshed the same way after <repo>'s. In each repository origin,
# when there is one, is fetched first, then the other remotes. Each fetch is
# bounded to <seconds> (default 30) and is non-interactive. When <deadline>
# (epoch seconds) is given, each fetch is also bounded to an even share of the
# time left before it among the remotes still to fetch in both repositories,
# so one remote that hangs cannot take the time of the ones after it, <project>'s
# included; a remote whose turn comes after <deadline> is not fetched.
# --no-prune keeps a branch a remote has dropped visible whatever fetch.prune
# says, and the explicit refspec covers every branch even when a clone tracks
# only some of them.
# A fetch that fails, times out, or is not made only leaves the last-known refs
# in place; its remote is appended to FM_DOD_REFRESH_FAILED (", "-separated),
# with " (project clone)" after a <project> remote, so a refusal can say its
# verdict used those refs. Always returns 0.
# The named-head gate below owns this refresh.
FM_DOD_REFRESH_FAILED=
fm_dod_refresh_remote_refs() {  # <repo> [<seconds>] [<deadline>] [<project>]
  # measured: value=30 date=2026-12-04 host=Mac-Studio margin=23x (a non-interactive git fetch of origin from this worktree took 1.31 s)
  local repo=$1 seconds=${2:-30} deadline=${3:-} project=${4:-} where dir label remote first rest remotes='' pending=0 bound left
  [ -n "$repo" ] && [ -d "$repo" ] || return 0
  for where in repo project; do
    dir=$repo
    [ "$where" = repo ] || dir=$project
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    first='' rest=''
    while IFS= read -r remote; do
      case "$remote" in
        ''|no-mistakes) continue ;;
        origin) first="$where origin"$'\n' ;;
        *) rest="$rest$where $remote"$'\n' ;;
      esac
      pending=$((pending + 1))
    done <<EOF
$(git -C "$dir" remote 2>/dev/null)
EOF
    remotes="$remotes$first$rest"
  done
  while read -r where remote; do
    [ -n "$remote" ] || continue
    dir=$repo label=''
    [ "$where" = repo ] || { dir=$project; label=' (project clone)'; }
    bound=$seconds
    if [ -n "$deadline" ]; then
      left=$((deadline - $(date +%s)))
      [ "$left" -le 0 ] || left=$(((left + pending - 1) / pending))
      [ "$left" -ge "$bound" ] || bound=$left
    fi
    pending=$((pending - 1))
    [ "$bound" -gt 0 ] \
      && GIT_TERMINAL_PROMPT=0 fm_run_timed "$bound" git -C "$dir" fetch --quiet --no-prune --no-tags --no-recurse-submodules \
        "$remote" "+refs/heads/*:refs/remotes/$remote/*" </dev/null >/dev/null 2>&1 \
      || FM_DOD_REFRESH_FAILED="$FM_DOD_REFRESH_FAILED${FM_DOD_REFRESH_FAILED:+, }$remote$label"
  done <<EOF
$remotes
EOF
  return 0
}

# 0 when <sha> is on a ref that survives the disposable worktree, read from the
# refs as they are now.
fm_dod_named_head_on_surviving_ref() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 mode=$3 sha=$4 gate_mirror='refs/remotes/no-mistakes/*'
  fm_dod_ref_contains "$wt" refs/remotes "$sha" "$gate_mirror" && return 0
  fm_dod_ref_contains "$project" refs/remotes "$sha" "$gate_mirror" && return 0
  [ "$mode" = local-only ] && fm_dod_ref_contains "$project" refs/heads "$sha"
}

# 0 when <sha> is reachable from a ref that survives the disposable worktree:
# any remote-tracking ref except the local no-mistakes gate mirror
# (refs/remotes/no-mistakes/*, which never leaves this machine), or - for
# local-only - heads in the project clone. The gate mirror does not count even
# after a refresh.
# In no-mistakes mode the pipeline pushes from its own gate clone, so origin
# can hold a head that neither this copy nor the project clone has fetched.
# When the caller sets FM_DOD_REFRESH_REMOTES=1, a head those refs do not show
# triggers one fm_dod_refresh_remote_refs of the copy, and of the project clone
# when its git directory differs, bounded at 30 seconds per fetch, and is then
# checked again. When FM_DOD_REFRESH_DEADLINE (epoch seconds) is also set, the
# whole refresh, every fetch in both repositories together, ends by then, and
# none is made once it has passed. Without FM_DOD_REFRESH_REMOTES the check
# reads the refs as they are and makes no network call. FM_DOD_REFRESH_FAILED
# names any remote that could not be refreshed, including one left unfetched
# because the deadline had passed.
fm_dod_named_head_reachable_outside_worktree() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 deadline=${FM_DOD_REFRESH_DEADLINE:-} wt_common project_common separate=''
  FM_DOD_REFRESH_FAILED=
  fm_dod_named_head_on_surviving_ref "$@" && return 0
  [ "${FM_DOD_REFRESH_REMOTES:-0}" = 1 ] || return 1
  case "$deadline" in
    0*|*[!0-9]*) return 1 ;;
  esac
  if [ -n "$project" ] && [ -d "$project" ]; then
    wt_common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || wt_common=
    project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || project_common=
    if [ -n "$project_common" ] && [ "$project_common" != "$wt_common" ]; then
      separate=$project
    fi
  fi
  fm_dod_refresh_remote_refs "$wt" 30 "$deadline" "$separate"
  fm_dod_named_head_on_surviving_ref "$@"
}

# 0 only for an actually merged PR this task recorded, never for a merely
# recorded open PR head. Used by the narrow already-landed cleanup path when a
# review re-read is impossible because the worker copy is gone.
fm_dod_pr_merged_on_forge() {  # <state> <id> <url>
  [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] || return 1
  ( fm_pr_url_parse "$3" \
    && fm_pr_poll_merge_already_notified "$1" "$2" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" )
}

# Completion eligibility, including local-only reconciliation, is owned by this file's header.
# There is no free-text SHA scan: a SHA that happens to appear in the note is
# not the named head. Only an actually merged PR whose worker copy is gone is
# accepted without re-reading that copy.
# Returns 0 for an accepted or ungated claim, 1 when refused, or 2 when the
# no-mistakes run did not answer in time (unknown: nothing was refused and the
# claim is judged again on a later read); only a nonzero return prints a one-line
# reason. <state> <id> <meta> supply pr=,
# pr_head=, and the merge-notified marker; <meta> may be a captured copy
# (bin/fm-fleet-snapshot.sh), so the marker is read from <state>.
fm_dod_accept_ship_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta>]
  local kind=$1 mode=$2 wt=$3 project=$4 line=$5 state=${6:-} id=${7:-} meta=${8:-} url sha gerrit recorded
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 0
  url=$(fm_dod_pr_url_from_done_note "$(status_line_note "$line")") || url=''
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    # The one evidence-free final acceptance: the PR is actually merged and
    # this copy is gone, so no review re-read is possible. A recorded open PR
    # head never qualifies.
    if fm_dod_pr_merged_on_forge "$state" "$id" "$url"; then
      return 0
    fi
    printf '%s\n' "named head cannot be verified: worktree missing"
    return 1
  fi
  if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s\n' "named head cannot be verified: worktree is not a git copy"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
    printf '%s\n' "named head could not be resolved"
    return 1
  }
  gerrit=0
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = gerrit ] && gerrit=1
  # Gerrit can publish before the pipeline's fix commits are recovered. The
  # actionable custody refusal must come first: the run result it names is not
  # in this copy yet, so the published head cannot be validated until recovery.
  if [ "$gerrit" = 1 ]; then
    recorded=0
    if [ -n "$url" ] && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
      recorded=1
    fi
    # A recorded Gerrit pr= is written only after the live published-tree check
    # accepted it, so it can avoid a later forge read; it never skips the local
    # custody check below. An unrecorded change still refuses while the forge
    # read is skipped.
    if [ "${FM_CREW_STATE_NO_FORGE:-0}" = 1 ] && [ "$recorded" != 1 ]; then
      printf '%s\n' "named head $sha cannot be verified locally: forge read skipped"
      return 1
    fi
  fi
  if [ -n "$url" ] && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
    return 0
  fi
  if [ "$gerrit" = 0 ] && fm_dod_note_reports_published_change "$(status_line_note "$line")"; then
    printf '%s\n' "the published-for-review report does not name a Gerrit change in the canonical https://<host>/c/<project>/+/<number> form"
    return 1
  fi
  if [ "$gerrit" = 1 ]; then
    if fm_dod_gerrit_change_carries_head "$wt" "$url"; then
      return 0
    fi
    printf '%s\n' "named head $sha is not the published content of $url: the change's current patch set does not carry this copy's HEAD tree, or it could not be read"
    return 1
  fi
  if fm_dod_named_head_reachable_outside_worktree "$wt" "$project" "$mode" "$sha"; then
    return 0
  fi
  if [ -n "$FM_DOD_REFRESH_FAILED" ]; then
    printf '%s\n' "named head $sha is unreachable outside the worker copy; could not refresh remote: $FM_DOD_REFRESH_FAILED, so this verdict used the last-known refs and the work may be there; retry once the remote is reachable"
    return 1
  fi
  printf '%s\n' "named head $sha is unreachable outside the worker copy"
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    -h|--help)
      printf '%s\n' 'Usage: source bin/fm-dod-lib.sh'
      ;;
    *) echo 'error: source bin/fm-dod-lib.sh (or --help)' >&2; exit 2 ;;
  esac
fi
