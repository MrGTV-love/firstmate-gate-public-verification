#!/usr/bin/env bash
# Model-check the wake queue model with TLC.
# Usage: check.sh [config]   (default WakeQueue.cfg; see SKILL.md)
# Exit status is TLC's: 0 = every property holds, nonzero = a violation or error.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cfg=${1:-WakeQueue.cfg}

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
status=0
"$java_bin" -XX:+UseParallelGC -cp "$jar" tlc2.TLC \
  -deadlock -workers auto -metadir "$meta" -config "$cfg" WakeQueue.tla || status=$?
exit "$status"
