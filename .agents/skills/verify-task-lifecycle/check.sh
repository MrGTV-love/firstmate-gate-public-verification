#!/usr/bin/env bash
# Model-check the task lifecycle model with TLC.
# Usage: check.sh [config]   one config, relative to this folder (default:
#                            the three targets, TaskLifecycle.cfg,
#                            TaskCustody.cfg and MergeGate.cfg; see SKILL.md)
#        check.sh --all      all three targets and every variants/*.cfg
# One config: TLC checks every property in one run.  On a violation the run
# is repeated once per PROPERTY line, because TLC names a violated invariant
# but not a violated temporal property; each violated property is printed
# with TLC's path to it: the shortest one for an invariant or safety
# property, a lasso for a liveness property.  Exit status is the first
# violation's TLC status (12 invariant, 13 temporal or action property, so
# the safety property MergeSafe exits 13), 0 when every property
# holds, and TLC's own status for any other failure.
# Each check in a config must be 'INVARIANT Name' or 'PROPERTY Name' on its
# own line, so the runner can isolate it; any other layout, a missing Java
# runtime or a missing tla2tools.jar exits 2.
# --all: exits 0 only when each config violates exactly the properties on its
# "Violates:" comment line.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

java_bin=${FM_TLA_JAVA:-}
if [ -z "$java_bin" ]; then
  for candidate in "${JAVA_HOME:+$JAVA_HOME/bin/java}" /opt/homebrew/opt/openjdk/bin/java /usr/local/opt/openjdk/bin/java; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      java_bin=$candidate
      break
    fi
  done
fi
jar=${FM_TLA2TOOLS_JAR:-"/Applications/TLA+ Toolbox.app/Contents/Eclipse/tla2tools.jar"}
case $java_bin in /*|"") ;; */*) java_bin=$PWD/$java_bin ;; esac
case $jar in /*) ;; *) jar=$PWD/$jar ;; esac

if [ -z "$java_bin" ] || ! "$java_bin" -version >/dev/null 2>&1; then
  echo "check.sh: no Java runtime; run 'brew install openjdk' or set FM_TLA_JAVA" >&2
  exit 2
fi
if [ ! -f "$jar" ]; then
  echo "check.sh: tla2tools.jar not found at $jar; run 'brew install --cask tla+-toolbox' or set FM_TLA2TOOLS_JAR" >&2
  exit 2
fi

meta=$(mktemp -d "${TMPDIR:-/tmp}/fm-tlc.XXXXXX")
trap 'rm -rf "$meta"' EXIT
cd "$here"

# tlc CONFIG OUTPUT [WORKERS]: run TLC on the model; its status is the
# function's.  A run whose path is printed uses one worker, so the path is
# breadth-first and the shortest.
tlc() {
  "$java_bin" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers "${3:-auto}" \
    -metadir "$(mktemp -d "$meta/run.XXXXXX")" -config "$1" TaskLifecycle.tla >"$2" 2>&1
}

# path OUTPUT: TLC's error and the behavior that reaches it.
path() {
  awk '/^Error:/ { on = 1 } /^[0-9,]+ states generated|^Finished checking temporal/ { on = 0 } on' "$1"
}

# check CONFIG: print each violated property and its path; record the names
# in $meta/violated; return the first violation's status.
check() {
  local cfg=$1 all=$meta/all out=$meta/out first=0 status=0 rc prop name
  : >"$meta/violated"
  if ! awk '
    { sub(/\\\*.*/, "") }
    /^[[:space:]]*$/ { next }
    after && !/^[[:space:]]*(SPECIFICATION|INIT|NEXT|CONSTANTS?|INVARIANTS?|PROPERTY|CONSTRAINTS?|ACTION_CONSTRAINTS?|SYMMETRY|VIEW|CHECK_DEADLOCK|POSTCONDITION|ALIAS)([[:space:]]|$)/ { bad = 1 }
    { after = 0 }
    /PROPERT|INVARIANT/ { after = 1; if (!/^[[:space:]]*(PROPERTY|INVARIANTS?)[[:space:]]+[A-Za-z0-9_]+[[:space:]]*$/) bad = 1 }
    END { exit bad }
  ' "$cfg"; then
    echo "check.sh: $cfg: cannot isolate checks; write each as 'INVARIANT Name' or 'PROPERTY Name' on its own line" >&2
    return 2
  fi
  tlc "$cfg" "$all" || first=$?
  if [ "$first" -eq 0 ]; then
    echo "$cfg: every property holds over $(sed -n 's/^[0-9]* states generated, \([0-9]*\) distinct states found.*/\1/p' "$all") distinct states"
    return 0
  fi
  if [ "$first" -ne 12 ] && [ "$first" -ne 13 ]; then
    tail -n 20 "$all" >&2
    echo "check.sh: TLC failed on $cfg with status $first" >&2
    return "$first"
  fi
  sed -n 's/^[[:space:]]*PROPERTY[[:space:]]\{1,\}\([A-Za-z0-9_]*\).*/\1/p' "$cfg" >"$meta/props"
  while read -r prop <&3; do
    grep -Ev '^[[:space:]]*(PROPERTY|INVARIANTS?)[[:space:]]' "$cfg" >"$meta/one.cfg"
    printf 'PROPERTY %s\n' "$prop" >>"$meta/one.cfg"
    rc=0
    tlc "$meta/one.cfg" "$out" 1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      continue
    fi
    if [ "$rc" -ne 12 ] && [ "$rc" -ne 13 ]; then
      tail -n 20 "$out" >&2
      echo "check.sh: TLC failed on $cfg ($prop) with status $rc" >&2
      return "$rc"
    fi
    echo "$cfg: $prop violated (TLC status $rc)"
    path "$out"
    echo "$prop" >>"$meta/violated"
    [ "$status" -ne 0 ] || status=$rc
  done 3<"$meta/props"
  # Each invariant runs alone, so one failure cannot hide or stand in for another.
  sed -n 's/^[[:space:]]*INVARIANTS\{0,1\}[[:space:]]\{1,\}\([A-Za-z0-9_]*\).*/\1/p' "$cfg" >"$meta/invs"
  while read -r name <&3; do
    grep -Ev '^[[:space:]]*(PROPERTY|INVARIANTS?)[[:space:]]' "$cfg" >"$meta/inv.cfg"
    printf 'INVARIANT %s\n' "$name" >>"$meta/inv.cfg"
    rc=0
    tlc "$meta/inv.cfg" "$out" 1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      continue
    fi
    if [ "$rc" -ne 12 ] && [ "$rc" -ne 13 ]; then
      tail -n 20 "$out" >&2
      echo "check.sh: TLC failed on $cfg ($name) with status $rc" >&2
      return "$rc"
    fi
    echo "$cfg: $name violated (TLC status $rc)"
    path "$out"
    echo "$name" >>"$meta/violated"
    [ "$status" -ne 0 ] || status=$rc
  done 3<"$meta/invs"
  return "$status"
}

targets=(TaskLifecycle.cfg TaskCustody.cfg MergeGate.cfg)

if [ "${1:-}" != --all ]; then
  [ "$#" -gt 0 ] || set -- "${targets[@]}"
  rc=0
  for cfg in "$@"; do
    status=0
    check "$cfg" || status=$?
    [ "$rc" -ne 0 ] || rc=$status
  done
  exit "$rc"
fi

failed=0
for cfg in "${targets[@]}" variants/*.cfg; do
  want=$(sed -n 's/^\\\* Violates: \(.*\)\.$/\1/p' "$cfg" | tr ' ' '\n' | { grep -vx none || true; } | sort | tr '\n' ' ')
  rc=0
  check "$cfg" >"$meta/report" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 12 ] && [ "$rc" -ne 13 ]; then
    exit "$rc"
  fi
  got=$(sort "$meta/violated" | tr '\n' ' ')
  if [ "$want" = "$got" ]; then
    echo "ok   $cfg violates: ${got:-none}"
  else
    echo "FAIL $cfg violates: ${got:-none}; its Violates line says: ${want:-none}"
    cat "$meta/report"
    failed=1
  fi
done
exit "$failed"
