#!/usr/bin/env bash
# Model-check the Linear GRE <-> tasks-axi + refs/claims/GRE-<id> atomic CAS +
# rolling-main circuit breaker protocol with TLC.
#
# Usage:
#   check.sh                  run the target spec (VernantDispatch.cfg)
#   check.sh <config>         run one config relative to this folder
#   check.sh --all            verify target passes all 4 invariants AND every negative
#                             mutation variant violates its declared Violates: line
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

meta=$(mktemp -d "${TMPDIR:-/tmp}/fm-vernant-tlc.XXXXXX")
trap 'rm -rf "$meta"' EXIT
cd "$here"

run_tlc() {
  "$java_bin" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers "${3:-1}" \
    -metadir "$(mktemp -d "$meta/run.XXXXXX")" -config "$1" VernantDispatch.tla >"$2" 2>&1
}

extract_path() {
  awk '/^Error:/ { on = 1 } /^[0-9,]+ states generated|^Finished checking temporal/ { on = 0 } on' "$1"
}

check_one() {
  local cfg=$1 all=$meta/all out=$meta/out first=0 status=0 rc name
  : >"$meta/violated"
  run_tlc "$cfg" "$all" auto || first=$?
  if [ "$first" -eq 0 ]; then
    echo "$cfg: every invariant holds over $(sed -n 's/^[0-9,]* states generated, \([0-9,]*\) distinct states found.*/\1/p' "$all") distinct states"
    return 0
  fi
  if [ "$first" -ne 12 ] && [ "$first" -ne 13 ]; then
    tail -n 25 "$all" >&2
    echo "check.sh: TLC failed on $cfg with status $first" >&2
    return "$first"
  fi
  sed -n 's/^[[:space:]]*INVARIANT[[:space:]]\{1,\}\([A-Za-z0-9_]*\).*/\1/p' "$cfg" >"$meta/invs"
  while read -r name <&3; do
    grep -Ev '^[[:space:]]*INVARIANT[[:space:]]' "$cfg" >"$meta/inv.cfg"
    printf 'INVARIANT %s\n' "$name" >>"$meta/inv.cfg"
    rc=0
    run_tlc "$meta/inv.cfg" "$out" 1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      continue
    fi
    if [ "$rc" -ne 12 ] && [ "$rc" -ne 13 ]; then
      tail -n 25 "$out" >&2
      echo "check.sh: TLC failed on $cfg ($name) with status $rc" >&2
      return "$rc"
    fi
    echo "$cfg: $name violated (TLC status $rc)"
    extract_path "$out"
    echo "$name" >>"$meta/violated"
    [ "$status" -ne 0 ] || status=$rc
  done 3<"$meta/invs"
  return "$status"
}

if [ "${1:-}" != "--all" ]; then
  [ "$#" -gt 0 ] || set -- VernantDispatch.cfg
  rc=0
  for cfg in "$@"; do
    st=0
    check_one "$cfg" || st=$?
    [ "$rc" -ne 0 ] || rc=$st
  done
  exit "$rc"
fi

failed=0
for cfg in VernantDispatch.cfg variants/*.cfg; do
  want=$(sed -n 's/^\\\* Violates: \(.*\)\.$/\1/p' "$cfg" | tr ' ' '\n' | { grep -vx none || true; } | sort | tr '\n' ' ')
  rc=0
  check_one "$cfg" >"$meta/report" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 12 ] && [ "$rc" -ne 13 ]; then
    exit "$rc"
  fi
  got=$(sort "$meta/violated" | tr '\n' ' ')
  if [ "$want" = "$got" ]; then
    echo "ok   $cfg violates: ${got:-none}"
    if [ -n "$got" ]; then
      cat "$meta/report"
    fi
  else
    echo "FAIL $cfg violates: ${got:-none}; expected: ${want:-none}"
    cat "$meta/report"
    failed=1
  fi
done
exit "$failed"
