#!/usr/bin/env bash
# Shared fixtures for the delivery-contract test groups:
# tests/fm-task-delivery.test.sh and tests/fm-task-delivery-dod.test.sh.
# This file defines no test cases. Each fake home it builds carries a fake
# `tmux` that exits non-zero, so a spawn that clears every brief and delivery
# check still creates no window or worktree.
# The groups that source this file read globals it assigns, so they read as
# "unused" here.
# shellcheck disable=SC2034
set -u


# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
BRIEF="$ROOT/bin/fm-brief.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
PROJECT_MODE="$ROOT/bin/fm-project-mode.sh"
MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-delivery)

# A home with one registered project, one project directory, and a fake tmux that
# refuses, so a spawn that clears the delivery checks still creates nothing.
# Echoes "<home>|<project-dir>|<fakebin>".
make_home() {  # <name> [<registry-line>...]
  local name=$1 home projects fakebin
  shift
  home="$TMP_ROOT/$name/home"
  projects="$TMP_ROOT/$name/projects"
  fakebin="$TMP_ROOT/$name/bin"
  mkdir -p "$home/data" "$home/state" "$home/config" "$projects/proj" "$fakebin"
  git -C "$projects/proj" init -q || fail "could not initialize project fixture"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$home/data/projects.md"
  fi
  printf '%s\n' "$home|$projects/proj|$fakebin"
}

# A hand-written brief whose task contract is adopted, so only the delivery
# contract line decides the spawn.
write_brief() {  # <home> <id> [<recorded-mode>]
  local home=$1 id=$2 mode=${3:-}
  mkdir -p "$home/data/$id"
  {
    printf 'You are a crewmate.\n\n# Task\n## Captain'\''s intent\nExercise the delivery contract.\n\n## Firstmate spec\nVerify the selected delivery behavior.\n\n# Definition of done\n'
    [ -z "$mode" ] || printf 'Delivery contract: mode=%s\n' "$mode"
  } | fm_test_brief "$home/data/$id/brief.md"
}

fill_task_subsections() {  # <file> <intent> <spec>
  local file=$1 intent=$2 spec=$3 content
  content=$(cat "$file")
  content=${content//'{TASK}'/$intent}
  content=${content//'{FIRSTMATE_SPEC}'/$spec}
  # These fixtures answer the scaffold's exclusion list the way a task with no
  # exclusions does.
  content=$(printf '%s\n' "$content" | awk '
    { print }
    $0 == "### Out of scope" { print "None." }
  ')
  printf '%s\n' "$content" > "$file"
}

# Fills the Task subsections and adopts the task contract, so a spawn gets past
# every brief-content refusal.
fill_brief_subsections() {  # <file> <intent> <spec>
  fill_task_subsections "$@"
  fill_whole_dod "$1"
}

run_spawn() {  # <home> <fakebin> <spawn-args...>
  local home=$1 fakebin=$2
  shift 2
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/projects-unused" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

fill_dod_placeholder() {  # <file> <token> <text>
  local file=$1 token=$2 text=$3 content
  content=$(cat "$file")
  content=${content//"$token"/$text}
  printf '%s\n' "$content" > "$file"
}

# Adopts the task contract the brief's contract= line names and fills a ship's
# PR size budget, so a spawn gets past every Definition Of Done refusal.
fill_whole_dod() {  # <file>
  grep -q '^contract=' "$1" || fail "$1 names no contract to adopt"
  fm_test_contract_brief "$1"
}
