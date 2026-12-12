#!/usr/bin/env bash
# fm-tool-fake-fixture.sh <registry-in> <registry-out> <cache-dir> <id> <executable>:
# make lint resolve tool <id> to a copy of <executable>. Writes <registry-in>
# to <registry-out> with this platform's binary digest for <id> set to the
# fake's, and places the copy at its cache path under <cache-dir>, created
# private to this user as the resolver requires. Prints that path. Lint never
# takes a pinned tool from PATH, so this is the only way a fake reaches it;
# the bash and Python fixtures all register fakes through it.
set -eu
umask 022
[ "$#" -eq 5 ] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 2; }
registry_in=$1 registry_out=$2 cache=$3 id=$4 fake=$5
# shellcheck source=bin/fm-tools-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/fm-tools-lib.sh"
platform=$(fm_tool_platform)
sha=$(fm_tool_sha256 "$fake")
awk -F '\t' -v OFS='\t' -v id="$id" -v p="$platform" -v s="$sha" \
  '$1 == "asset" && $2 == id && $3 == p { if ($5 == "raw") $8 = s; $9 = s } { print }' "$registry_in" > "$registry_out.new.$$"
mv "$registry_out.new.$$" "$registry_out"
path=$(FM_TOOLS_FILE=$registry_out FM_TOOLS_DIR=$cache fm_tool_cache_path "$id")
mkdir -p "$(dirname "$path")"
cp "$fake" "$path"
chmod 0755 "$path"
printf '%s\n' "$path"
