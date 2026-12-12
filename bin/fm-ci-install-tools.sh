#!/usr/bin/env bash
# fm-ci-install-tools.sh - install CI's pinned npm tools in one npm resolution.
#
# Every CI job that needs tasks-axi, Pi, TypeScript, or @types/node installs it
# through this script, reading tool versions, package names, and the single
# npm-before cutoff strictly from bin/fm-tools.tsv via bin/fm-tools-lib.sh
# (overridable only with FM_TOOLS_FILE for tests). Each tool is an exact
# release, and npm resolves every transitive dependency as of the registry's
# npm-before instant (npm install --before). Pinning the tools alone is not
# enough: their dependencies declare ranges, so a job could still request a
# transitive version published seconds earlier, before the registry mirror
# served it, and fail with ETARGET.
#
# Trust model: npm verifies fetched tarball SHA-512 SRI digests against the
# configured npm registry during install, which trusts the configured npm
# registry rather than a repository-pinned lockfile or digest of installed
# bytes and transitive dependencies. To prevent a pre-populated prefix or a
# redirected launcher from bypassing verification, this script requires a fresh
# (nonexistent or empty), privately owned absolute --prefix directory (never an
# ambient global npm prefix) and verifies every requested package's installed
# package.json, declared bin launcher realpath inside its installed package
# directory, and exact executable --version probe before emitting any
# environment exports.
#
# Pre-install validation refuses (exit 2) before invoking npm on any unreadable
# or malformed registry, duplicate tool ID across any kind, missing or
# non-calendar npm-before instant, non-exact x.y.z version, non-registry npm
# package specifier (URLs, git refs, local paths), unknown tool argument,
# relative/non-empty/non-private --prefix, or --github-env with GITHUB_ENV
# unset. An npm failure exits with npm's status. A post-install verification
# failure exits 1 without emitting any exports.
#
# Moving a pin: update the tool row in bin/fm-tools.tsv to
# `npm view <package> version`, and advance npm-before only when needed so it
# stays after every pinned npm release (`npm view <package> time`) and already
# in the past.
#
# Usage:
#   fm-ci-install-tools.sh [options] <tool>...
#
# Tools:
#   tasks-axi, pi, typescript, types-node
#
# Options:
#   --prefix <dir>     Install into this fresh absolute prefix directory.
#                      Defaults to a fresh mode-0700 mktemp directory under
#                      $(fm_tools_dir)/npm.
#   --env-file <path>  Append verified KEY=VALUE exports to <path>.
#   --github-env       Append verified KEY=VALUE exports to $GITHUB_ENV.
#   --print-env        Print verified shell `export KEY='VALUE'` lines to stdout
#                      (npm output is sent to stderr).
#   -h, --help         Print this usage.
set -eu

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=bin/fm-tools-lib.sh
. "$SELF_DIR/fm-tools-lib.sh"

usage() {
  sed -n '2,/^set -eu$/{/^set -eu$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

die() {
  printf 'fm-ci-install-tools.sh: %s\n' "$*" >&2
  exit 2
}

fail_verify() {
  printf 'fm-ci-install-tools.sh: verification failed: %s\n' "$*" >&2
  exit 1
}

# Validate an exact UTC ISO-8601 instant with real calendar date bounds.
validate_utc_instant() {  # <instant>
  local instant=$1 year month day hour minute second max_day
  [[ $instant =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$ ]] || return 1
  year=$((10#${BASH_REMATCH[1]}))
  month=$((10#${BASH_REMATCH[2]}))
  day=$((10#${BASH_REMATCH[3]}))
  hour=$((10#${BASH_REMATCH[4]}))
  minute=$((10#${BASH_REMATCH[5]}))
  second=$((10#${BASH_REMATCH[6]}))
  ((month >= 1 && month <= 12 && hour <= 23 && minute <= 59 && second <= 59)) || return 1
  case "$month" in
    4|6|9|11) max_day=30 ;;
    2)
      if (((year % 4 == 0 && year % 100 != 0) || (year % 400 == 0))); then
        max_day=29
      else
        max_day=28
      fi
      ;;
    *) max_day=31 ;;
  esac
  ((day >= 1 && day <= max_day))
}

# Strict npm registry package name check: rejects URLs, git refs, local paths,
# traversal segments, uppercase letters, and whitespace.
validate_npm_package_name() {  # <pkg>
  local pkg=$1
  [ -n "$pkg" ] || return 1
  [ "${#pkg}" -le 214 ] || return 1
  case "$pkg" in
    *..*|*:*|*[[:space:]]*) return 1 ;;
  esac
  LC_ALL=C awk -v p="$pkg" 'BEGIN { exit !(p ~ /^(@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/) }'
}

# Map each known npm tool id to its executable name under <prefix>/bin, or empty
# when the package ships type declarations with no CLI executable.
tool_executable_name() {  # <tool-id>
  case "$1" in
    tasks-axi) printf '%s\n' tasks-axi ;;
    pi) printf '%s\n' pi ;;
    typescript) printf '%s\n' tsc ;;
    types-node) printf '\n' ;;
    *) return 1 ;;
  esac
}

# Verify that <dir> (an existing directory) is privately owned by this user,
# not a symlink, not group/other writable, and that every ancestor up to / is
# owned by this user or root and not writable by others unless sticky.
verify_private_prefix() {  # <dir>
  perl -MCwd=realpath -MFcntl=:mode -e '
    my ($dir) = @ARGV;
    my @lst = lstat($dir) or exit 1;
    exit 1 if S_ISLNK($lst[2]) || !S_ISDIR($lst[2]);
    my $real = realpath($dir);
    exit 1 unless defined $real;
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
    my @st = lstat($real) or exit 1;
    exit 1 if S_ISLNK($st[2]) || !S_ISDIR($st[2]);
    exit 1 if $st[4] != $< || ($st[2] & 022);
    exit 1 if acl_grants_write($real);
    my $node = $real;
    $node =~ s{/[^/]*$}{};
    while ($node ne "") {
      my @ast = lstat($node) or exit 1;
      exit 1 if S_ISLNK($ast[2]);
      exit 1 if $ast[4] != $< && $ast[4] != 0;
      exit 1 if ($ast[2] & 022) && !($ast[2] & S_ISVTX);
      exit 1 if acl_grants_write($node);
      $node =~ s{/[^/]*$}{};
    }
    my @rst = lstat("/") or exit 1;
    exit 1 if $rst[4] != 0 || (($rst[2] & 022) && !($rst[2] & S_ISVTX));
    exit 1 if acl_grants_write("/");
    exit 0' "$1"
}

# Verify that <dir>'s nearest existing ancestor is safe before creating <dir>.
verify_prefix_ancestor() {  # <dir>
  local probe=$1
  while [ ! -e "$probe" ] && [ ! -L "$probe" ] && [ "$probe" != / ]; do
    probe=$(dirname "$probe")
  done
  perl -MCwd=realpath -MFcntl=:mode -e '
    my ($node) = @ARGV;
    my $real = realpath($node);
    exit 1 unless defined $real;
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
    while ($real ne "") {
      my @st = lstat($real) or exit 1;
      exit 1 if S_ISLNK($st[2]);
      exit 1 if $st[4] != $< && $st[4] != 0;
      exit 1 if ($st[2] & 022) && !($st[2] & S_ISVTX);
      exit 1 if acl_grants_write($real);
      $real =~ s{/[^/]*$}{};
    }
    my @rst = lstat("/") or exit 1;
    exit 1 if $rst[4] != 0 || (($rst[2] & 022) && !($rst[2] & S_ISVTX));
    exit 1 if acl_grants_write("/");
    exit 0' "$probe"
}

# Verify installed package metadata and (when exe is non-empty) launcher
# realpath containment and package.json bin target agreement.
verify_installed_package() {  # <prefix> <pkg> <version> <exe>
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json
import os
import sys

prefix, pkg, expected_ver, exe = sys.argv[1:5]
real_prefix = os.path.realpath(prefix)
node_modules = os.path.join(real_prefix, "lib", "node_modules")
pkg_parts = pkg.split("/")
pkg_dir = os.path.join(node_modules, *pkg_parts)

if not os.path.isdir(pkg_dir):
    sys.stderr.write(f"installed package directory missing: {pkg_dir}\n")
    sys.exit(1)

real_pkg_dir = os.path.realpath(pkg_dir)
if not (real_pkg_dir == node_modules or real_pkg_dir.startswith(node_modules + os.sep)):
    sys.stderr.write(f"installed package directory escapes prefix: {pkg_dir} -> {real_pkg_dir}\n")
    sys.exit(1)

pkg_json_path = os.path.join(real_pkg_dir, "package.json")
if not os.path.isfile(pkg_json_path):
    sys.stderr.write(f"missing package.json for {pkg}: {pkg_json_path}\n")
    sys.exit(1)
real_pkg_json = os.path.realpath(pkg_json_path)
if not real_pkg_json.startswith(real_pkg_dir + os.sep):
    sys.stderr.write(f"package.json escapes package directory: {pkg_json_path} -> {real_pkg_json}\n")
    sys.exit(1)

try:
    with open(real_pkg_json, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    sys.stderr.write(f"unreadable package.json for {pkg}: {exc}\n")
    sys.exit(1)

if not isinstance(data, dict):
    sys.stderr.write(f"malformed package.json for {pkg}\n")
    sys.exit(1)

actual_name = data.get("name")
actual_ver = data.get("version")
if actual_name != pkg:
    sys.stderr.write(f"package.json name mismatch for {pkg}: got {actual_name!r}\n")
    sys.exit(1)
if actual_ver != expected_ver:
    sys.stderr.write(f"package.json version mismatch for {pkg}: expected {expected_ver!r}, got {actual_ver!r}\n")
    sys.exit(1)

if not exe:
    sys.exit(0)

launcher = os.path.join(real_prefix, "bin", exe)
if not os.path.exists(launcher) or not os.access(launcher, os.X_OK):
    sys.stderr.write(f"expected executable launcher missing or not executable: {launcher}\n")
    sys.exit(1)

bin_field = data.get("bin")
declared = None
if isinstance(bin_field, str):
    unscoped = pkg.split("/")[-1]
    if exe == unscoped:
        declared = bin_field
elif isinstance(bin_field, dict):
    val = bin_field.get(exe)
    if isinstance(val, str):
        declared = val

if not declared:
    sys.stderr.write(f"{pkg} package.json declares no bin entry for '{exe}'\n")
    sys.exit(1)

expected_target = os.path.realpath(os.path.join(real_pkg_dir, declared))
if not expected_target.startswith(real_pkg_dir + os.sep) or not os.path.isfile(expected_target):
    sys.stderr.write(f"{pkg} declared bin target '{declared}' does not resolve inside {real_pkg_dir}\n")
    sys.exit(1)

real_launcher = os.path.realpath(launcher)
if not real_launcher.startswith(real_pkg_dir + os.sep):
    sys.stderr.write(f"launcher {launcher} resolves outside {real_pkg_dir} (got {real_launcher})\n")
    sys.exit(1)
if real_launcher != expected_target:
    sys.stderr.write(f"launcher {launcher} resolves to {real_launcher}, expected {expected_target}\n")
    sys.exit(1)
PY
}

shell_quote_single() {  # <value>
  local escaped
  escaped=$(printf '%s' "$1" | sed "s/'/'\\\\''/g")
  printf "'%s'" "$escaped"
}

PREFIX_ARG=
ENV_FILE=
WRITE_GITHUB_ENV=0
PRINT_ENV=0
REQUESTED=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --prefix)
      [ "$#" -ge 2 ] || die "--prefix requires a directory argument"
      PREFIX_ARG=$2
      shift 2
      ;;
    --prefix=*)
      PREFIX_ARG=${1#--prefix=}
      [ -n "$PREFIX_ARG" ] || die "--prefix requires a directory argument"
      shift
      ;;
    --env-file)
      [ "$#" -ge 2 ] || die "--env-file requires a file path"
      ENV_FILE=$2
      shift 2
      ;;
    --env-file=*)
      ENV_FILE=${1#--env-file=}
      [ -n "$ENV_FILE" ] || die "--env-file requires a file path"
      shift
      ;;
    --github-env)
      WRITE_GITHUB_ENV=1
      shift
      ;;
    --print-env)
      PRINT_ENV=1
      shift
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        REQUESTED+=("$1")
        shift
      done
      ;;
    -*)
      die "unknown option '$1'"
      ;;
    *)
      REQUESTED+=("$1")
      shift
      ;;
  esac
done

[ "${#REQUESTED[@]}" -gt 0 ] || die "usage: fm-ci-install-tools.sh [--prefix <dir>] [--env-file <path>] [--github-env] [--print-env] <tool>..."

if [ "$WRITE_GITHUB_ENV" -eq 1 ] && [ -z "${GITHUB_ENV:-}" ]; then
  die "--github-env requires GITHUB_ENV to be set"
fi

# Validate the whole registry (unique tool IDs across all kinds, exact 7-field
# tool rows, single valid calendar npm-before instant, and every npm tool row)
# before running npm.
all_ids=$(fm_tool_ids) || die "invalid tool registry $(fm_tools_file)"
[ -n "$all_ids" ] || die "no tools found in $(fm_tools_file)"

cutoff=$(fm_tool_npm_before) || die "invalid npm-before cutoff in $(fm_tools_file)"
validate_utc_instant "$cutoff" \
  || die "npm-before must be a valid UTC calendar instant YYYY-MM-DDTHH:MM:SSZ, got '$cutoff'"

npm_ids=$(fm_tool_ids npm) || die "could not read npm tools from $(fm_tools_file)"
[ -n "$npm_ids" ] || die "no npm tools found in $(fm_tools_file)"

known=
while IFS= read -r id; do
  [ -n "$id" ] || continue
  row=$(fm_tool_row "$id") || die "invalid tool row for '$id' in $(fm_tools_file)"
  IFS=$'\t' read -r _id _kind version package _probe_args _probe_prefix <<EOF
$row
EOF
  validate_npm_package_name "$package" \
    || die "$id uses non-registry npm package specifier '$package'"
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "$id pins $package@$version, which is not an exact x.y.z release"
  tool_executable_name "$id" >/dev/null \
    || die "npm tool '$id' has no executable/env mapping in fm-ci-install-tools.sh"
  known="$known $id"
done <<EOF
$npm_ids
EOF

# Resolve requested tools in order, deduplicating repeats while rejecting any
# unknown or non-npm tool before touching the prefix or invoking npm.
REQ_IDS=()
REQ_PKGS=()
REQ_VERS=()
REQ_EXES=()
SPECS=()

for want in "${REQUESTED[@]}"; do
  found=0
  while IFS= read -r id; do
    [ "$id" = "$want" ] || continue
    found=1
    break
  done <<EOF
$npm_ids
EOF
  [ "$found" -eq 1 ] || die "unknown npm tool '$want' (known:$known)"
  seen=0
  for prev in ${REQ_IDS[@]+"${REQ_IDS[@]}"}; do
    [ "$prev" = "$want" ] && seen=1 && break
  done
  [ "$seen" -eq 0 ] || continue
  row=$(fm_tool_row "$want") || die "invalid tool row for '$want'"
  IFS=$'\t' read -r _id _kind version package _probe_args _probe_prefix <<EOF
$row
EOF
  exe=$(tool_executable_name "$want") || die "npm tool '$want' has no executable mapping"
  REQ_IDS+=("$want")
  REQ_PKGS+=("$package")
  REQ_VERS+=("$version")
  REQ_EXES+=("$exe")
  SPECS+=("$package@$version")
done

# Validate and prepare a fresh, privately owned absolute prefix directory.
if [ -n "$PREFIX_ARG" ]; then
  case "$PREFIX_ARG" in
    /*) ;;
    *) die "--prefix must be an absolute path, got '$PREFIX_ARG'" ;;
  esac
  [ ! -L "$PREFIX_ARG" ] || die "--prefix must not be a symbolic link: $PREFIX_ARG"
  if [ -e "$PREFIX_ARG" ]; then
    [ -d "$PREFIX_ARG" ] || die "--prefix exists and is not a directory: $PREFIX_ARG"
    if [ -n "$(ls -A "$PREFIX_ARG" 2>/dev/null)" ]; then
      die "--prefix directory is not empty: $PREFIX_ARG (a fresh empty directory is required)"
    fi
    verify_private_prefix "$PREFIX_ARG" \
      || die "--prefix directory $PREFIX_ARG or an ancestor is not private to this user"
  else
    verify_prefix_ancestor "$PREFIX_ARG" \
      || die "parent of --prefix $PREFIX_ARG is not private to this user"
    (umask 077 && mkdir -p "$PREFIX_ARG") \
      || die "cannot create --prefix directory $PREFIX_ARG"
    verify_private_prefix "$PREFIX_ARG" \
      || die "--prefix directory $PREFIX_ARG is not private to this user after creation"
  fi
  PREFIX=$(cd -P -- "$PREFIX_ARG" && pwd -P)
else
  tools_root=$(fm_tools_dir) || die "cannot resolve tool cache root"
  fm_tool_private_chain "$tools_root" \
    || die "$tools_root or a directory above it is not private to this user"
  npm_root="$tools_root/npm"
  [ ! -L "$npm_root" ] || die "$npm_root must not be a symbolic link"
  (umask 077 && mkdir -p "$npm_root") || die "cannot create $npm_root"
  fm_tool_private_chain "$npm_root" \
    || die "$npm_root is not private to this user"
  PREFIX=$(umask 077 && mktemp -d "$npm_root/install.XXXXXX") \
    || die "cannot create fresh npm prefix under $npm_root"
  PREFIX=$(cd -P -- "$PREFIX" && pwd -P)
fi

if [ "$PRINT_ENV" -eq 1 ]; then
  npm install -g --prefix "$PREFIX" "--before=$cutoff" "${SPECS[@]}" >&2
  npm ls -g --prefix "$PREFIX" --depth 0 "${REQ_PKGS[@]}" >&2
else
  npm install -g --prefix "$PREFIX" "--before=$cutoff" "${SPECS[@]}"
  npm ls -g --prefix "$PREFIX" --depth 0 "${REQ_PKGS[@]}"
fi

# Verify every requested package before emitting any env exports.
ENV_KEYS=()
ENV_VALS=()
i=0
while [ "$i" -lt "${#REQ_IDS[@]}" ]; do
  id=${REQ_IDS[$i]}
  pkg=${REQ_PKGS[$i]}
  ver=${REQ_VERS[$i]}
  exe=${REQ_EXES[$i]}
  verify_installed_package "$PREFIX" "$pkg" "$ver" "$exe" \
    || fail_verify "$id ($pkg@$ver)"
  if [ -n "$exe" ]; then
    probe_why=$(fm_tool_probe "$id" "$PREFIX/bin/$exe") \
      || fail_verify "$id ($PREFIX/bin/$exe): $probe_why"
  fi
  case "$id" in
    tasks-axi)
      ENV_KEYS+=(FM_TASKS_AXI_BIN)
      ENV_VALS+=("$PREFIX/bin/tasks-axi")
      ;;
    pi)
      ENV_KEYS+=(FM_PI_BIN FM_PI_PACKAGE_DIR)
      ENV_VALS+=("$PREFIX/bin/pi" "$PREFIX/lib/node_modules/$pkg")
      ;;
    typescript)
      ENV_KEYS+=(FM_TSC_BIN)
      ENV_VALS+=("$PREFIX/bin/tsc")
      ;;
    types-node)
      ENV_KEYS+=(FM_TYPES_NODE_DIR)
      ENV_VALS+=("$PREFIX/lib/node_modules/$pkg")
      ;;
  esac
  i=$((i + 1))
done

# Emit verified exports only after every check succeeded.
if [ -n "$ENV_FILE" ]; then
  i=0
  while [ "$i" -lt "${#ENV_KEYS[@]}" ]; do
    printf '%s=%s\n' "${ENV_KEYS[$i]}" "${ENV_VALS[$i]}" >> "$ENV_FILE"
    i=$((i + 1))
  done
fi

if [ "$WRITE_GITHUB_ENV" -eq 1 ]; then
  i=0
  while [ "$i" -lt "${#ENV_KEYS[@]}" ]; do
    printf '%s=%s\n' "${ENV_KEYS[$i]}" "${ENV_VALS[$i]}" >> "$GITHUB_ENV"
    i=$((i + 1))
  done
fi

if [ "$PRINT_ENV" -eq 1 ]; then
  i=0
  while [ "$i" -lt "${#ENV_KEYS[@]}" ]; do
    printf 'export %s=%s\n' "${ENV_KEYS[$i]}" "$(shell_quote_single "${ENV_VALS[$i]}")"
    i=$((i + 1))
  done
fi
