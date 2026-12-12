#!/usr/bin/env bash
# Initialize a directory as an operational Firstmate primary home.
#
# A fresh git clone of Firstmate is an inert code checkout by default so
# developers can open coding agents in it without triggering the fleet lock,
# session-start digest, or supervisor hooks. Running this command once turns
# the target directory (the current repo root by default, or any separate
# FM_HOME path) into an operational primary home by writing .fm-primary-home
# and creating its state/ directory.
#
# Usage: fm-init-home.sh [dir]
#   dir   Operational home directory to initialize. Defaults to FM_HOME when
#         set, otherwise this script's parent repository root.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

usage() {
  cat <<'EOF'
usage: fm-init-home.sh [dir]

Initialize a directory as an operational Firstmate primary home by writing
.fm-primary-home and creating state/. Defaults to FM_HOME or the repo root.
EOF
}

TARGET=
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf 'fm-init-home: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$TARGET" ]; then
        printf 'fm-init-home: unexpected argument: %s\n' "$1" >&2
        usage >&2
        exit 2
      fi
      TARGET=$1
      shift
      ;;
  esac
done

if [ -z "$TARGET" ]; then
  TARGET="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
fi

if [ -L "$TARGET/.fm-dev-checkout" ] || [ -f "$TARGET/.fm-dev-checkout" ]; then
  printf 'fm-init-home: %s is marked as a dev checkout (.fm-dev-checkout); remove that marker or pass a separate operational home path\n' "$TARGET" >&2
  exit 1
fi

if [ -L "$TARGET/.fm-secondmate-home" ] || [ -f "$TARGET/.fm-secondmate-home" ]; then
  printf 'fm-init-home: %s is a secondmate home (.fm-secondmate-home); secondmate homes are seeded with bin/fm-home-seed.sh\n' "$TARGET" >&2
  exit 1
fi

if [ -L "$TARGET/.fm-primary-home" ]; then
  printf 'fm-init-home: %s/.fm-primary-home must be a regular file, not a symlink\n' "$TARGET" >&2
  exit 1
fi

mkdir -p "$TARGET/state" || {
  printf 'fm-init-home: could not create %s/state\n' "$TARGET" >&2
  exit 1
}

if [ ! -f "$TARGET/.fm-primary-home" ]; then
  printf 'fm-primary-home v1\n' > "$TARGET/.fm-primary-home" || {
    printf 'fm-init-home: could not write %s/.fm-primary-home\n' "$TARGET" >&2
    exit 1
  }
fi

printf 'initialized primary home: %s\n' "$TARGET"
exit 0
