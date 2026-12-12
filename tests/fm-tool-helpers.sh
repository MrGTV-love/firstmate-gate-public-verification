#!/usr/bin/env bash
# Shared fixtures for the pinned tool suites (tests/fm-tool.test.sh and
# tests/fm-tool-cli.test.sh): a private registry (FM_TOOLS_FILE) and cache
# (FM_TOOLS_DIR) per case, with a curl stub serving archives the test builds,
# so no case touches the network or the operator's cache.
# The suites that source this file read globals it assigns, so they read as
# "unused" here.
# shellcheck disable=SC2034
set -u
# The resolver refuses a cache another account could write; build every
# fixture cache the way it does, whatever umask the runner set.
umask 022

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-tools-lib.sh
. "$ROOT/bin/fm-tools-lib.sh"

TOOL="$ROOT/bin/fm-tool.sh"
LINT="$ROOT/bin/fm-lint.sh"
LINT_WF="$ROOT/bin/fm-lint-workflows.sh"
PLATFORM=$(fm_tool_platform) || fail "this host is not a supported platform"

# fm_tool_test_world <name>: a private registry, cache, archive store and
# fakebin. Prints the directory; the caller exports its FM_TOOLS_* paths.
fm_tool_test_world() {
  local dir
  dir=$(fm_test_tmproot "fm-tool-$1")
  mkdir -p "$dir/store" "$dir/cache" "$dir/marks"
  fm_tool_stub_curl "$(fm_fakebin "$dir")"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/sleep"
  chmod +x "$dir/fakebin/sleep"
  : > "$dir/fm-tools.tsv"
  printf '%s\n' "$dir"
}

# A curl stub: serves <store>/<basename of the URL> to -o, or a latest-release
# JSON document from FM_STUB_LATEST_<repo slug> for the release API. Logs every
# URL to FM_STUB_CURL_LOG, fails the first FM_STUB_CURL_FAIL_UNTIL calls, fails
# every call when FM_STUB_CURL_OFFLINE=1, sleeps FM_STUB_CURL_DELAY first, and
# holds the transfer open until the file FM_STUB_CURL_GATE exists, and makes
# the directory FM_STUB_CURL_OPEN_DIR writable by everyone mid-transfer.
# With FM_STUB_CURL_STALL=1 it models a stalled transfer: it records the
# --max-time deadline it was given and ends the way curl does when it expires.
fm_tool_stub_curl() {
  cat > "$1/curl" <<'SH'
#!/usr/bin/env bash
url= out= deadline=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    --max-time) deadline=$2; shift 2 ;;
    -H)
      [ -z "${FM_STUB_CURL_HEADER_LOG:-}" ] || printf '%s\n' "$2" >> "$FM_STUB_CURL_HEADER_LOG"
      shift 2
      ;;
    --max-filesize) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf '%s\n' "$url" >> "$FM_STUB_CURL_LOG"
count=$(grep -c . "$FM_STUB_CURL_LOG")
[ "${FM_STUB_CURL_OFFLINE:-0}" != 1 ] || exit 6
if [ "${FM_STUB_CURL_STALL:-0}" = 1 ]; then
  # A transfer that never progresses ends only at curl's own deadline (exit 28).
  printf '%s\n' "${deadline:-none}" >> "$FM_STUB_CURL_LOG.deadlines"
  exit 28
fi
[ "$count" -gt "${FM_STUB_CURL_FAIL_UNTIL:-0}" ] || exit 22
[ -z "${FM_STUB_CURL_DELAY:-}" ] || /bin/sleep "$FM_STUB_CURL_DELAY"
# A download the test holds open until it creates the gate file.
if [ -n "${FM_STUB_CURL_GATE:-}" ]; then
  while [ ! -e "$FM_STUB_CURL_GATE" ]; do /bin/sleep 0.05; done
fi
# Model another account opening a cache directory while a download is in flight.
[ -z "${FM_STUB_CURL_OPEN_DIR:-}" ] || chmod 0777 "$FM_STUB_CURL_OPEN_DIR"
# Model a checkout that rewrites the registry while a download is in flight.
[ -z "${FM_STUB_REWRITE_FROM:-}" ] || cp "$FM_STUB_REWRITE_FROM" "$FM_STUB_REWRITE_TO"
case "$url" in
  https://api.github.com/repos/*/releases/latest)
    slug=${url#https://api.github.com/repos/}
    slug=${slug%/releases/latest}
    file="$FM_STUB_STORE/latest-${slug//\//-}.json"
    [ -f "$file" ] || exit 22
    cat "$file"
    ;;
  https://registry.npmjs.org/*/latest)
    slug=${url#https://registry.npmjs.org/}
    slug=${slug%/latest}
    file="$FM_STUB_STORE/npm-${slug}.json"
    [ -f "$file" ] || exit 22
    cat "$file"
    ;;
  *)
    if [ -n "${FM_STUB_CURL_SYMLINK_TO:-}" ]; then
      ln -s "$FM_STUB_CURL_SYMLINK_TO" "$out"
      exit 0
    fi
    [ -f "$FM_STUB_STORE/${url##*/}" ] || exit 22
    cp "$FM_STUB_STORE/${url##*/}" "$out"
    ;;
esac
SH
  chmod +x "$1/curl"
}

# fm_tool_fake_binary <path> <version> <style> <mark-dir>: a stand-in tool that
# records every run in <mark-dir>. style shellcheck prints "version: <v>" on its
# second line for --version; style actionlint prints <v> first for -version.
# Any other call logs its arguments to <mark-dir>/calls.
fm_tool_fake_binary() {
  local path=$1 version=$2 style=$3 marks=$4
  mkdir -p "$(dirname "$path")"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\n" "$$" >> %q\n' "$marks/runs"
    case "$style" in
      shellcheck)
        # shellcheck disable=SC2016 # The generated script, not this one, expands $1.
        printf 'if [ "${1:-}" = --version ]; then printf "ShellCheck - shell script analysis tool\\nversion: %s\\n"; exit 0; fi\n' "$version"
        ;;
      actionlint)
        # shellcheck disable=SC2016 # The generated script, not this one, expands $1.
        printf 'if [ "${1:-}" = -version ]; then printf "%s\\ninstalled by test\\n"; exit 0; fi\n' "$version"
        ;;
      herdr)
        # shellcheck disable=SC2016 # The generated script, not this one, expands $1.
        printf 'if [ "${1:-}" = --version ]; then printf "herdr %s\\n"; exit 0; fi\n' "$version"
        ;;
      herdr-glued)
        # shellcheck disable=SC2016 # The generated script, not this one, expands $1.
        printf 'if [ "${1:-}" = --version ]; then printf "herdr%s\\n"; exit 0; fi\n' "$version"
        ;;
      treehouse)
        # shellcheck disable=SC2016 # The generated script, not this one, expands $1.
        printf 'if [ "${1:-}" = --version ]; then printf "v%s\\n"; exit 0; fi\n' "$version"
        ;;
    esac
    printf 'printf "%%s\\n" "$*" >> %q\n' "$marks/calls"
    printf 'exit 0\n'
  } > "$path"
  chmod 0755 "$path"
}

# fm_tool_publish <world> <id> <version> <style> <format> <member-template>
#   [archive-sha-override] [binary-sha-override] [probe-args] [probe-prefix]:
# build a release archive holding the fake at <member> plus an unrelated
# member, store it, and write the tool and this platform's asset rows.
fm_tool_publish() {
  local world=$1 id=$2 version=$3 style=$4 format=$5 member_t=$6
  local archive_override=${7:-} binary_override=${8:-} probe_args=${9:-} probe_prefix=${10:-}
  local member name build archive_sha binary_sha bin_file
  member=${member_t//\{version\}/$version}
  build="$world/build-$id-$version"
  rm -rf "$build"
  mkdir -p "$build"
  if [ "$format" = raw ]; then
    bin_file="$build/$id"
    fm_tool_fake_binary "$bin_file" "$version" "$style" "$world/marks"
    binary_sha=$(fm_tool_sha256 "$bin_file")
    name="$id-$PLATFORM"
    cp "$bin_file" "$world/store/$name"
    archive_sha=$binary_sha
  else
    fm_tool_fake_binary "$build/$member" "$version" "$style" "$world/marks"
    binary_sha=$(fm_tool_sha256 "$build/$member")
    printf 'not part of the pin\n' > "$build/unrelated-member"
    name="$id-v{version}.$PLATFORM.$format"
    case "$format" in
      tar.xz) (cd "$build" && tar -cJf "$world/store/${name//\{version\}/$version}" "$member" unrelated-member) ;;
      tar.gz) (cd "$build" && tar -czf "$world/store/${name//\{version\}/$version}" "$member" unrelated-member) ;;
    esac || fail "could not build the $format fixture archive"
    archive_sha=$(fm_tool_sha256 "$world/store/${name//\{version\}/$version}")
  fi
  if [ -z "$probe_args" ]; then
    case "$style" in
      shellcheck) probe_args=--version probe_prefix=version: ;;
      herdr|herdr-glued) probe_args=--version probe_prefix=herdr ;;
      treehouse) probe_args=--version probe_prefix=v ;;
      *) probe_args=-version probe_prefix=- ;;
    esac
  fi
  awk -F '\t' -v id="$id" '$2 != id' "$world/fm-tools.tsv" > "$world/fm-tools.tsv.new"
  mv "$world/fm-tools.tsv.new" "$world/fm-tools.tsv"
  printf 'tool\t%s\texact\t%s\tfixture/%s\t%s\t%s\n' "$id" "$version" "$id" "$probe_args" "$probe_prefix" \
    >> "$world/fm-tools.tsv"
  printf 'asset\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$PLATFORM" "$name" "$format" "$member_t" 10000000 \
    "${archive_override:-$archive_sha}" "${binary_override:-$binary_sha}" >> "$world/fm-tools.tsv"
}

# Run bin/fm-tool.sh (or another command) inside a world.
fm_tool_in() {
  local world=$1
  shift
  PATH="$world/fakebin:$PATH" FM_TOOLS_FILE="$world/fm-tools.tsv" FM_TOOLS_DIR="$world/cache" \
    FM_STUB_STORE="$world/store" FM_STUB_CURL_LOG="$world/curl.log" "$@"
}

fm_tool_assert_no_staging() {
  local leftover
  leftover=$(find "$1/cache" -name '.stage.*' 2>/dev/null)
  [ -z "$leftover" ] || fail "staging was left behind: $leftover"
}

# fm_tool_path_shadow <world>: a directory of shellcheck and actionlint that
# record any run and fail, for the front of PATH. The system PATH stays whole
# (Ubuntu runners keep bash and a packaged ShellCheck in one directory), and a
# lint that looked a linter up on PATH would run the shadow.
fm_tool_path_shadow() {
  local id
  mkdir -p "$1/shadow"
  for id in shellcheck actionlint; do
    # shellcheck disable=SC2016 # $0 belongs to the written script.
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$0" >> "%s/shadow.log"\nexit 1\n' "$1" > "$1/shadow/$id"
    chmod +x "$1/shadow/$id"
  done
  printf '%s\n' "$1/shadow"
}
