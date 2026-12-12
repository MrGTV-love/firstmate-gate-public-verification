#!/usr/bin/env bash
# fm-tools-lib.sh - resolve a pinned tool to its verified binary for exactly the
# version bin/fm-tools.tsv names. Sourced; bash 3.2.
#
# bin/fm-tools.tsv is the one place a pinned tool version, asset name, archive
# member, and sha256 are written; this library is its only parser and
# bin/fm-tool.sh is its CLI. FM_TOOLS_FILE points every reader at another
# registry (tests only); nothing else overrides a version.
#
# An exact pin never comes from PATH. It resolves to
#   <cache>/<id>/<version>/<platform>-<binary-sha256>/<id>
# where <cache> is fm_tools_dir.
# Each asset row records two digests: the official release archive's and the
# extracted executable's. Install checks both; every later use checks the
# executable's digest before running it, so a cached file is never executed
# unless its bytes are the ones the registry names. Two registries that give a
# version different bytes resolve to different paths.
#
# An existing cache file that is not a regular executable with the registry's
# digest is refused with the rm line that clears it; resolution never runs or
# silently replaces it.
#
# Install is lockless and idempotent. It downloads, verifies, extracts and
# probes inside a staging directory beside the target (same filesystem), then
# publishes the executable with one link(2), which never replaces an existing
# file: a caller that loses the race validates the winner instead. Readers see
# no file or a complete verified one. The installer removes its own staging on
# any exit it can trap; a SIGKILLed installer leaves a .stage.* directory that
# resolution never reads.
#
# Trust boundary: the cache and every directory on the way to it are closed to
# other accounts (fm_tool_private_chain). The current user's own account is the
# boundary, as it is for the checkout: a process running as this user could
# swap a file between its hash and its execution.

[ -n "${FM_TOOLS_LIB_LOADED:-}" ] && return 0
FM_TOOLS_LIB_LOADED=1

FM_TOOLS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_TOOL_DOWNLOAD_ATTEMPTS=6
# Set only by fm_tool_path for the one resolution it runs; see fm_tools_dir.
fm_tools_root_pinned=

fm_tool_err() {
  printf 'fm-tool: %s\n' "$*" >&2
}

fm_tools_file() {
  printf '%s\n' "${FM_TOOLS_FILE:-$FM_TOOLS_LIB_DIR/fm-tools.tsv}"
}

# fm_tools_dir: the binary cache root. A GitHub Actions job (RUNNER_TEMP is set
# only by the runner) gets a job-private cache, so no job, hosted or
# self-hosted, reuses another's files; keying on RUNNER_TEMP rather than
# GITHUB_ACTIONS keeps that true for tests that clear GITHUB_ACTIONS to
# exercise local modes.
# The root must be absolute: callers change directory, so a relative root would
# name different caches from different places. It is created writable by this
# user only and printed as its real path, so the path the ownership walk checks
# is the path staged into, validated, and handed to callers, with no symbolic
# link left on it to re-point.
# Inside one fm_tool_path resolution the root is computed once and every later
# call returns that same path, so the path checked, staged into, validated and
# returned is one path even if a link above it is re-pointed mid-resolution;
# a component turned into a link afterwards fails the ownership walk.
fm_tools_dir() {
  local dir
  if [ -n "$fm_tools_root_pinned" ]; then
    printf '%s\n' "$fm_tools_root_pinned"
    return 0
  fi
  if [ -n "${FM_TOOLS_DIR:-}" ]; then
    dir=$FM_TOOLS_DIR
  elif [ -n "${RUNNER_TEMP:-}" ]; then
    dir=$RUNNER_TEMP/fm-tools
  else
    dir=${XDG_CACHE_HOME:-$HOME/.cache}/firstmate/tools
  fi
  case "$dir" in
    /*) ;;
    *) fm_tool_err "tool cache root $dir is not absolute; set FM_TOOLS_DIR to an absolute path"; return 1 ;;
  esac
  if ! (umask 022 && mkdir -p "$dir") 2>/dev/null || ! dir=$(cd -P -- "$dir" && pwd -P); then
    fm_tool_err "cannot create the tool cache root $dir"
    return 1
  fi
  printf '%s\n' "$dir"
}

# fm_tool_row <id>: the tool row's fields after the type, tab-separated:
# id kind version release-repo probe-args probe-prefix
fm_tool_row() {
  local id=$1 file row rc=0
  file=$(fm_tools_file)
  [ -r "$file" ] || { fm_tool_err "registry $file is not readable"; return 1; }
  row=$(awk -F '\t' -v id="$id" '
    $1 == "tool" && $2 == id {
      if (NF != 7 || $2 == "" || $3 == "" || $4 == "" || $5 == "" || $6 == "" || $7 == "") {
        bad = 1
        exit 2
      }
      print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7
    }
    END { if (bad) exit 2 }' "$file") || rc=$?
  if [ "$rc" -eq 2 ]; then
    fm_tool_err "tool '$id' row in $file must have 7 non-empty tab-separated fields"
    return 1
  elif [ "$rc" -ne 0 ]; then
    return 1
  fi
  [ -n "$row" ] || { fm_tool_err "no tool '$id' in $file"; return 1; }
  # A second row for one key would be silently shadowed; refuse it across all kinds.
  [ "$(printf '%s\n' "$row" | wc -l | tr -d ' ')" -eq 1 ] \
    || { fm_tool_err "tool '$id' has more than one row in $file"; return 1; }
  printf '%s\n' "$row"
}

# fm_tool_ids [kind]: every tool id, optionally of one kind, in registry order.
# Validates every tool row's exact field count and unique IDs across all kinds.
fm_tool_ids() {
  local kind=${1:-} file out rc=0
  file=$(fm_tools_file)
  [ -r "$file" ] || { fm_tool_err "registry $file is not readable"; return 1; }
  out=$(awk -F '\t' -v kind="$kind" '
    $1 == "tool" {
      if (NF != 7 || $2 == "" || $3 == "" || $4 == "" || $5 == "" || $6 == "" || $7 == "") {
        printf "bad-fields\t%s\n", $2 > "/dev/stderr"
        bad = 2
        exit 2
      }
      if (++seen[$2] > 1) {
        printf "duplicate\t%s\n", $2 > "/dev/stderr"
        bad = 3
        exit 3
      }
      if (kind == "" || $3 == kind) print $2
    }
    END { if (bad) exit bad }' "$file" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 2 ]; then
    fm_tool_err "malformed tool row in $file (expected 7 non-empty tab-separated fields)"
    return 1
  elif [ "$rc" -eq 3 ]; then
    fm_tool_err "duplicate tool id in $file (tool IDs must be unique across all kinds)"
    return 1
  elif [ "$rc" -ne 0 ]; then
    return 1
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
}

# fm_tool_npm_before: the single npm-before UTC instant in the registry.
fm_tool_npm_before() {
  local file out rc=0
  file=$(fm_tools_file)
  [ -r "$file" ] || { fm_tool_err "registry $file is not readable"; return 1; }
  out=$(awk -F '\t' '
    $1 == "npm-before" {
      if (NF != 2 || $2 == "") {
        bad = 2
        exit 2
      }
      count++
      val = $2
    }
    END {
      if (bad) exit bad
      if (count == 0) exit 3
      if (count > 1) exit 4
      print val
    }' "$file") || rc=$?
  case "$rc" in
    0) printf '%s\n' "$out" ;;
    2) fm_tool_err "npm-before row in $file must have 2 non-empty tab-separated fields"; return 1 ;;
    3) fm_tool_err "no npm-before row in $file"; return 1 ;;
    4) fm_tool_err "more than one npm-before row in $file"; return 1 ;;
    *) return 1 ;;
  esac
}

# fm_tool_retired: every retired pin owner path the registry lists.
fm_tool_retired() {
  awk -F '\t' '$1 == "retired" { print $2 }' "$(fm_tools_file)"
}

fm_tool_kind() {
  local row
  row=$(fm_tool_row "$1") || return 1
  printf '%s\n' "$row" | awk -F '\t' '{ print $2 }'
}

fm_tool_version() {
  local row
  row=$(fm_tool_row "$1") || return 1
  printf '%s\n' "$row" | awk -F '\t' '{ print $3 }'
}

fm_tool_repo() {
  local row
  row=$(fm_tool_row "$1") || return 1
  printf '%s\n' "$row" | awk -F '\t' '{ print $4 }'
}

# fm_tool_version_ge <candidate> <floor>: compare two strict dotted numeric
# version tokens (optional leading "v", two or three base-10 segments; missing
# patch defaults to 0). Rejects four-part versions, prerelease/build suffixes,
# whitespace, and embedded newlines. Returns 0 when candidate >= floor, 1 when
# candidate < floor, and 2 when either argument is missing or invalid.
fm_tool_version_ge() {
  [ "$#" -eq 2 ] || return 2
  LC_ALL=C awk '
    function cmp_int(a, b) {
      sub(/^0+/, "", a); if (a == "") a = "0"
      sub(/^0+/, "", b); if (b == "") b = "0"
      if (length(a) != length(b)) return (length(a) > length(b)) ? 1 : -1
      if (a == b) return 0
      return (a > b) ? 1 : -1
    }
    function valid_ver(s) {
      return (index(s, "\n") == 0 && s ~ /^v?[0-9]+\.[0-9]+(\.[0-9]+)?$/)
    }
    BEGIN {
      cand = ARGV[1]
      flr = ARGV[2]
      if (!valid_ver(cand) || !valid_ver(flr)) exit 2
      sub(/^v/, "", cand)
      sub(/^v/, "", flr)
      cn = split(cand, c, ".")
      fn = split(flr, f, ".")
      if (cn == 2) c[3] = "0"
      if (fn == 2) f[3] = "0"
      for (i = 1; i <= 3; i++) {
        d = cmp_int(c[i], f[i])
        if (d > 0) exit 0
        if (d < 0) exit 1
      }
      exit 0
    }
  ' "$1" "$2"
}

# fm_tool_platform: this host as linux|darwin - x86_64|aarch64, or refuses.
fm_tool_platform() {
  local os arch
  os=$(uname -s)
  arch=$(uname -m)
  case "$os" in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    *) fm_tool_err "unsupported platform $os-$arch; pinned tools support linux and darwin on x86_64 and aarch64"; return 1 ;;
  esac
  case "$arch" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) fm_tool_err "unsupported platform $os-$arch; pinned tools support linux and darwin on x86_64 and aarch64"; return 1 ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

# fm_tool_asset <id> <platform>: asset-name format member max-bytes
# archive-sha256 binary-sha256, tab-separated, with {version} expanded.
fm_tool_asset() {
  local id=$1 platform=$2 version row
  version=$(fm_tool_version "$id") || return 1
  row=$(awk -F '\t' -v id="$id" -v p="$platform" -v v="$version" '
    $1 == "asset" && $2 == id && $3 == p {
      name = $4; member = $6
      gsub(/\{version\}/, v, name); gsub(/\{version\}/, v, member)
      print name "\t" $5 "\t" member "\t" $7 "\t" $8 "\t" $9
    }' "$(fm_tools_file)")
  [ -n "$row" ] || { fm_tool_err "no $platform asset for $id $version in $(fm_tools_file)"; return 1; }
  [ "$(printf '%s\n' "$row" | wc -l | tr -d ' ')" -eq 1 ] \
    || { fm_tool_err "the $platform asset for $id has more than one row in $(fm_tools_file)"; return 1; }
  # Both digests must be real sha256 values; a placeholder must never compare
  # equal to a hash that failed. Raw binaries carry no archive wrapper, so their
  # member must be "-" and both digests must agree on warm hits as well as cold.
  printf '%s\n' "$row" | awk -F '\t' '$5 ~ /^[0-9a-f]+$/ && length($5) == 64 && $6 ~ /^[0-9a-f]+$/ && length($6) == 64 { ok = 1 } END { exit !ok }' \
    || { fm_tool_err "the $platform asset for $id $version in $(fm_tools_file) needs two 64-hex sha256 digests"; return 1; }
  printf '%s\n' "$row" | awk -F '\t' '$2 != "raw" || $3 == "-" { ok = 1 } END { exit !ok }' \
    || { fm_tool_err "the $platform raw asset for $id $version in $(fm_tools_file) must use member '-'"; return 1; }
  printf '%s\n' "$row" | awk -F '\t' '$2 != "raw" || $5 == $6 { ok = 1 } END { exit !ok }' \
    || { fm_tool_err "the $platform raw asset for $id $version in $(fm_tools_file) must have matching archive and binary sha256 digests"; return 1; }
  printf '%s\n' "$row"
}

# fm_tool_cache_path <id>: where this host's verified binary lives; never installs.
fm_tool_cache_path() {
  local id=$1 kind version platform asset sha dir
  kind=$(fm_tool_kind "$id") || return 1
  if [ "$kind" = npm ]; then
    fm_tool_err "tool '$id' has kind 'npm' (install it with bin/fm-ci-install-tools.sh, not bin/fm-tool.sh path)"
    return 1
  elif [ "$kind" != exact ]; then
    fm_tool_err "tool '$id' has kind '$kind' (only 'exact' pins have a verified cache path)"
    return 1
  fi
  version=$(fm_tool_version "$id") || return 1
  platform=$(fm_tool_platform) || return 1
  asset=$(fm_tool_asset "$id" "$platform") || return 1
  sha=$(printf '%s\n' "$asset" | awk -F '\t' '{ print $6 }')
  dir=$(fm_tools_dir) || return 1
  printf '%s/%s/%s/%s-%s/%s\n' "$dir" "$id" "$version" "$platform" "$sha" "$id"
}

# fm_tool_probe <id> <binary>: 0 when the binary exits 0 and reports exactly the
# registry version; otherwise prints why on stdout and returns 1.
fm_tool_probe() {
  local id=$1 bin=$2 row version args prefix out rc reported
  row=$(fm_tool_row "$id") || return 1
  version=$(printf '%s\n' "$row" | awk -F '\t' '{ print $3 }')
  args=$(printf '%s\n' "$row" | awk -F '\t' '{ print $5 }')
  prefix=$(printf '%s\n' "$row" | awk -F '\t' '{ print $6 }')
  if [ "$args" = - ]; then
    out=$("$bin" 2>/dev/null) && rc=0 || rc=$?
  else
    out=$("$bin" "$args" 2>/dev/null) && rc=0 || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    printf 'version probe exited %s\n' "$rc"
    return 1
  fi
  reported=$(printf '%s\n' "$out" | awk -v p="$prefix" '
    p == "-" { line = $0; found = 1; exit }
    index($0, p) == 1 {
      rest = substr($0, length(p) + 1)
      if (length(p) == 1 || substr(p, length(p), 1) == ":") {
        line = rest; found = 1; exit
      }
      ch = substr(rest, 1, 1)
      if (ch == " " || ch == "\t") {
        line = rest; found = 1; exit
      }
    }
    END { if (found) { sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line); print line } }')
  if [ "$reported" != "$version" ]; then
    printf 'reports version %s, pinned %s\n' "${reported:-<none>}" "$version"
    return 1
  fi
  return 0
}

# fm_tool_sha256 <file>: its sha256, or refuses; a hasher failure never yields
# an empty or partial digest.
fm_tool_sha256() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum "$1" 2>/dev/null) || { fm_tool_err "cannot hash $1"; return 1; }
  elif command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 "$1" 2>/dev/null) || { fm_tool_err "cannot hash $1"; return 1; }
  else
    fm_tool_err "need sha256sum or shasum to verify a download"
    return 1
  fi
  out=${out%%[[:space:]]*}
  case "$out" in
    *[!0-9a-f]*|'') fm_tool_err "cannot hash $1"; return 1 ;;
  esac
  [ "${#out}" -eq 64 ] || { fm_tool_err "cannot hash $1"; return 1; }
  printf '%s\n' "$out"
}

# fm_tool_validate <id> <path>: 0 when the cache file is a regular executable
# whose digest is the registry's binary-sha256; otherwise refuses. Never
# executes the file.
fm_tool_validate() {
  local id=$1 path=$2 want actual why platform asset
  platform=$(fm_tool_platform) || return 1
  asset=$(fm_tool_asset "$id" "$platform") || return 1
  want=$(printf '%s\n' "$asset" | awk -F '\t' '{ print $6 }')
  if ! fm_tool_private_chain "$path"; then
    why="it or a directory above it, up to $(fm_tools_dir), is not owned by you or is writable by others"
  elif [ -L "$path" ] || [ ! -f "$path" ]; then
    why="not a regular file"
  elif [ ! -x "$path" ]; then
    why="not executable"
  elif ! actual=$(fm_tool_sha256 "$path" 2>/dev/null); then
    why="cannot be hashed"
  else
    [ "$actual" != "$want" ] || return 0
    why="digest $actual, registry $want"
  fi
  fm_tool_err "$id $(fm_tool_version "$id") cache file $path is invalid ($why); remove it with: rm -f '$path'"
  return 1
}

# fm_tool_private_chain <path>: true when no component of <path>, a cache file
# or directory under the root fm_tools_dir prints, is a symbolic link; it and
# every directory up to the root are owned by this user and writable by no one
# else; and every directory above the root is owned by this user or the system
# and either writable by no one else or sticky, as /tmp is. So no other account
# can swap the verified bytes or a directory on the way to them before they
# run. On macOS an access control list can grant write independently of the
# mode bits, so every node, the root and / included, must also carry no "allow"
# entry granting anything beyond reading, listing, searching or executing; a
# "deny" entry only narrows access. On Linux a POSIX ACL's mask is the group
# mode bits, so the mode check already covers its named entries. The header's
# trust boundary names what this does not cover.
fm_tool_private_chain() {
  local root
  root=$(fm_tools_dir) || return 1
  perl -MFcntl=:mode -e '
    my ($root, $path) = @ARGV;
    $path eq $root || index($path, "$root/") == 0 or exit 1;
    my %readonly = map { $_ => 1 } qw(read readattr readextattr readsecurity list search execute
      file_inherit directory_inherit limit_inherit only_inherit inherited);
    sub acl_grants_write {
      return 0 unless $^O eq "darwin";
      open(my $ls, "-|", "/bin/ls", "-lde", "--", $_[0]) or return 1;
      my $grants = 0;
      while (my $line = <$ls>) {
        next unless $line =~ /^\s*\d+: .* allow (\S+)\s*$/;
        $grants = 1 if grep { !$readonly{$_} } split /,/, $1;
      }
      close($ls) or return 1;
      return $grants;
    }
    my $node = $path;
    my $below = 1;
    while ($node ne "") {
      my @st = lstat($node) or exit 1;
      exit 1 if S_ISLNK($st[2]);
      if ($below) {
        exit 1 if $st[4] != $< || ($st[2] & 022);
      } else {
        exit 1 if $st[4] != $< && $st[4] != 0;
        exit 1 if ($st[2] & 022) && !($st[2] & S_ISVTX);
      }
      exit 1 if acl_grants_write($node);
      $below = 0 if $node eq $root;
      $node =~ s{/[^/]*$}{};
    }
    my @st = lstat("/") or exit 1;
    exit 1 if $st[4] != 0 || (($st[2] & 022) && !($st[2] & S_ISVTX));
    exit 1 if acl_grants_write("/");
    exit 0' "$root" "$1"
}

# fm_tool_requester_alive <id>: true while the process that asked for the tool
# ($$, the top-level shell even inside subshells) still runs and has not exited
# unreaped. A requester
# terminated by PID alone leaves its install subshell running; that subshell
# abandons the install at its next check instead of publishing for no one.
fm_tool_requester_alive() {
  local state table rc
  # A requester that has exited but is not yet reaped is a zombie: kill -0
  # still succeeds for it, so read its state instead. A sandboxed worker's
  # sandbox refuses setuid ps (exit 126); read the state through
  # bin/fm-proc-info.py there, and only when that too is unreadable fall back
  # to kill -0, which cannot tell a zombie apart.
  state=$(LC_ALL=C ps -o stat= -p "$$" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 126 ]; then
    if table=$(python3 "$FM_TOOLS_LIB_DIR/fm-proc-info.py" table pid,stat 2>/dev/null); then
      state=$(printf '%s\n' "$table" | awk -v p="$$" '$1 == p { print $2 }')
    elif kill -0 "$$" 2>/dev/null; then
      return 0
    else
      state=
    fi
  fi
  case "$state" in
    ''|*Z*|*E*) ;;
    *) return 0 ;;
  esac
  fm_tool_err "the process that requested $1 exited; nothing installed"
  return 1
}

# fm_tool_install <id>: download, verify, extract, probe, publish. Idempotent.
# fm_tool_platforms: every platform fm_tool_platform can name; each pinned
# tool carries one asset row for each.
fm_tool_platforms() {
  printf '%s\n' linux-x86_64 linux-aarch64 darwin-x86_64 darwin-aarch64
}

# fm_tool_fetch <id> <platform> <stage>: download the platform's release
# archive into the empty directory <stage>, check its digest, extract only its
# member, and check the member's digest; prints the extracted path. Never runs
# what it fetched. Gives up early when the requester has exited.
fm_tool_fetch() {
  local id=$1 platform=$2 stage=$3 version repo asset name format member max sha binsha url attempt actual
  version=$(fm_tool_version "$id") || return 1
  repo=$(fm_tool_repo "$id") || return 1
  asset=$(fm_tool_asset "$id" "$platform") || return 1
  IFS=$'\t' read -r name format member max sha binsha <<EOF
$asset
EOF
  url="https://github.com/$repo/releases/download/v$version/$name"
  printf 'fm-tool: fetching %s %s (%s) from %s\n' "$id" "$version" "$platform" "$url" >&2
  attempt=1
  # A stalled transfer must end the attempt, not hang lint.
  # measured: value=120 date=2026-12-06 host=Mac-Studio.local margin=27 (slowest pinned asset install 4.4 s under load average 126)
  while ! curl -fsSL --max-filesize "$max" --max-time 120 "$url" -o "$stage/$name"; do
    fm_tool_requester_alive "$id" || return 130
    if [ "$attempt" -ge "$FM_TOOL_DOWNLOAD_ATTEMPTS" ]; then
      fm_tool_err "could not download $id $version after $attempt attempts; with network access, run: bin/fm-tool.sh path $id"
      return 1
    fi
    sleep $((1 << (attempt - 1)))
    attempt=$((attempt + 1))
  done
  [ -f "$stage/$name" ] && [ ! -L "$stage/$name" ] || {
    fm_tool_err "downloaded $name is not a regular file; nothing installed"
    return 1
  }
  actual=$(fm_tool_sha256 "$stage/$name") || return 1
  [ "$actual" = "$sha" ] || {
    fm_tool_err "checksum mismatch for $name (expected $sha, got $actual); nothing installed"
    return 1
  }
  if [ "$format" = raw ]; then
    [ "$actual" = "$binsha" ] || {
      fm_tool_err "executable digest mismatch for $name (expected $binsha, got $actual); nothing installed"
      return 1
    }
    printf '%s\n' "$stage/$name"
    return 0
  fi
  mkdir "$stage/x" || return 1
  case "$format" in
    tar.xz) tar -xJf "$stage/$name" -C "$stage/x" "$member" ;;
    tar.gz) tar -xzf "$stage/$name" -C "$stage/x" "$member" ;;
    *) false ;;
  esac 2>/dev/null && [ -f "$stage/x/$member" ] && [ ! -L "$stage/x/$member" ] || {
    fm_tool_err "$name has no regular file $member ($format); nothing installed"
    return 1
  }
  actual=$(fm_tool_sha256 "$stage/x/$member") || return 1
  [ "$actual" = "$binsha" ] || {
    fm_tool_err "executable digest mismatch for $member in $name (expected $binsha, got $actual); nothing installed"
    return 1
  }
  printf '%s\n' "$stage/x/$member"
}

fm_tool_install() {
  local id=$1 version platform path parent rc root dir part rest
  version=$(fm_tool_version "$id") || return 1
  platform=$(fm_tool_platform) || return 1
  path=$(fm_tool_cache_path "$id") || return 1
  parent=$(dirname "$(dirname "$path")")
  root=$(fm_tools_dir) || return 1
  # One level at a time, each checked before anything is created inside it, so
  # a link or a directory another account can write is refused before it is
  # followed. Created writable by this user only, whatever the caller's umask;
  # mkdir never follows a link at the name it creates.
  dir=$root rest=${path#"$root"/}
  rest=${rest%/*}
  while :; do
    fm_tool_private_chain "$dir" || {
      fm_tool_err "$dir or a directory above it is not owned by you or is writable by others; nothing installed"
      return 1
    }
    [ -n "$rest" ] || break
    part=${rest%%/*}
    case "$rest" in */*) rest=${rest#*/} ;; *) rest= ;; esac
    dir=$dir/$part
    [ -e "$dir" ] || [ -L "$dir" ] || (umask 022 && mkdir "$dir") 2>/dev/null || [ -d "$dir" ] \
      || { fm_tool_err "cannot create $dir"; return 1; }
  done
  rc=0
  (
    # Staging and extraction create files private to this user whatever the
    # caller's umask, so the walk before the probe sees no group or other write.
    umask 077
    stage=
    trap '[ -z "$stage" ] || rm -rf "$stage"' EXIT
    trap 'exit 130' INT TERM HUP
    stage=$(mktemp -d "$parent/.stage.XXXXXX") \
      || { fm_tool_err "cannot create a staging directory in $parent"; exit 1; }
    bin=$(fm_tool_fetch "$id" "$platform" "$stage") || exit $?
    chmod 0755 "$bin"
    # The staged file runs for the first time in the probe, so its directories
    # are walked again first, as a cached file's are before it runs.
    fm_tool_private_chain "$bin" || {
      fm_tool_err "$stage or a directory above it is not owned by you or is writable by others; nothing installed"
      exit 1
    }
    why=$(fm_tool_probe "$id" "$bin") || {
      fm_tool_err "downloaded $id $why; nothing installed"
      exit 1
    }
    # Cancellation is honored up to this check, whose cutoff is the moment it
    # samples the requester's state. A requester that exits after that sample
    # may still see this complete, verified file published: publication is one
    # atomic link(2), and the file is the one any later resolution would install.
    fm_tool_requester_alive "$id" || exit 130
    # link(2) never replaces an existing file: EEXIST means another caller won.
    perl -MErrno=EEXIST -e 'link($ARGV[0], $ARGV[1]) and exit 0; exit($! == EEXIST ? 3 : 1)' \
      "$bin" "$path" && exit 0
    lrc=$?
    [ "$lrc" -eq 3 ] && exit 3
    fm_tool_err "could not publish $path"
    exit 1
  ) || rc=$?
  case "$rc" in
    0|3) fm_tool_validate "$id" "$path" || return 1 ;;
    *) return 1 ;;
  esac
  [ "$rc" -ne 0 ] || printf 'fm-tool: installed %s %s to %s\n' "$id" "$version" "$path" >&2
}

# fm_tool_path <id>: the absolute path of the verified binary; installs on a
# miss, refuses an invalid cache file. Every registry read for one resolution
# comes from one snapshot, a .registry.* file in the private cache root, so a
# checkout that rewrites the registry mid-way can never pair one row's digest
# with another row's path.
# The body is a subshell, so its traps never touch the caller's, and it outlives
# a requester terminated by PID alone long enough to remove its snapshot.
fm_tool_path() (
  snapshot=
  trap '[ -z "$snapshot" ] || rm -f "$snapshot"' EXIT
  trap 'exit 130' INT TERM HUP
  fm_tools_root_pinned=$(fm_tools_dir) || exit 1
  # The snapshot is read back several times, so it lives in the cache root,
  # which the walk proves closed to other accounts, never in a shared TMPDIR.
  fm_tool_private_chain "$fm_tools_root_pinned" || {
    fm_tool_err "$fm_tools_root_pinned or a directory above it is not owned by you or is writable by others; nothing resolved"
    exit 1
  }
  snapshot=$(umask 077 && mktemp "$fm_tools_root_pinned/.registry.XXXXXX") \
    || { fm_tool_err "cannot snapshot the registry"; exit 1; }
  cat "$(fm_tools_file)" > "$snapshot" 2>/dev/null \
    || { fm_tool_err "registry $(fm_tools_file) is not readable"; exit 1; }
  FM_TOOLS_FILE=$snapshot fm_tool_path_resolved "$1"
)

# fm_tool_path_version <path>: the version a resolved cache path holds, so a
# caller reports the version it runs without rereading a registry that may have
# changed since resolution.
fm_tool_path_version() {
  basename "$(dirname "$(dirname "$1")")"
}

fm_tool_path_resolved() {
  local id=$1 path
  path=$(fm_tool_cache_path "$id") || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    fm_tool_validate "$id" "$path" || return 1
  else
    fm_tool_install "$id" || return 1
  fi
  printf '%s\n' "$path"
}
