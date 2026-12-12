#!/usr/bin/env bash
# fm-tool.sh - CLI over bin/fm-tools.tsv, the pinned tool registry.
#
# bin/fm-tools-lib.sh owns parsing, the per-version cache, verification, and
# install; its header owns the resolution and trust contract.
#
# Usage:
#   fm-tool.sh version <id>              print the pinned version
#   fm-tool.sh path <id>                 print the verified binary's absolute
#                                        path, installing it on a miss
#   fm-tool.sh latest [--format tsv]     compare every registered tool whose
#                                        release-repo is not "-" with its
#                                        latest upstream release (GitHub or
#                                        npm). Exits 0 when at least one tool
#                                        resolves, 2 on bad args, unreadable or
#                                        empty registry, or when zero tools
#                                        resolve.
#   fm-tool.sh verify-assets             download every exact-pinned tool's
#                                        archive for every platform and check
#                                        both registry digests; exit 0 when all
#                                        match, 1 otherwise. Runs nothing it
#                                        downloads, and downloads only into a
#                                        private directory under the checked
#                                        tool cache root.
set -eu

# shellcheck source=bin/fm-tools-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-tools-lib.sh"

usage() {
  sed -n '2,/^set -eu$/{/^set -eu$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

# fm_tool_http_get <url> <accept> [bearer-token]: fetch a small release API
# JSON payload with curl, or return 2.
fm_tool_http_get() {
  local url=$1 accept=$2 token=${3:-}
  local -a headers
  command -v curl >/dev/null 2>&1 || return 2
  headers=(-H "Accept: $accept")
  if [ -n "$token" ]; then
    headers+=(-H "Authorization: Bearer $token")
  fi
  # measured: value=15 date=2026-10-27 host=Mac-Studio.local margin=36x (three public release API reads, slowest 0.414 s)
  curl -fsSL --max-time 15 "${headers[@]}" "$url" 2>/dev/null || return 2
}

# fm_tool_npm_encode <package>: URL-encode an npm package name for the
# registry wire path (preserving leading @, encoding / as %2F).
fm_tool_npm_encode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe="@"))' "$1"
}

# fm_tool_eval_latest <kind> <pinned> <repo>: read upstream JSON from stdin,
# validate SemVer 2.0.0 precedence, and print "<latest>\t<status>\t<url>".
# Any malformed JSON, version, or tag yields "-\tunknown\t-".
fm_tool_eval_latest() {
  python3 -c '
import json
import re
import sys

SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?"
    r"(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$"
)


def parse_semver(raw):
    if not isinstance(raw, str):
        return None
    m = SEMVER_RE.match(raw)
    if not m:
        return None
    core = (int(m.group(1)), int(m.group(2)), int(m.group(3)))
    pre = m.group(4).split(".") if m.group(4) is not None else []
    return core, pre


def cmp_semver(a, b):
    if a[0] != b[0]:
        return -1 if a[0] < b[0] else 1
    pre_a, pre_b = a[1], b[1]
    if not pre_a and not pre_b:
        return 0
    if not pre_a:
        return 1
    if not pre_b:
        return -1
    for ia, ib in zip(pre_a, pre_b):
        if ia == ib:
            continue
        na = ia.isdigit()
        nb = ib.isdigit()
        if na and nb:
            va, vb = int(ia), int(ib)
            if va != vb:
                return -1 if va < vb else 1
        elif na != nb:
            return -1 if na else 1
        else:
            return -1 if ia < ib else 1
    if len(pre_a) != len(pre_b):
        return -1 if len(pre_a) < len(pre_b) else 1
    return 0


def clean_field(value):
    return (
        isinstance(value, str)
        and bool(value)
        and not any(ord(ch) < 32 for ch in value)
    )


def unknown():
    print("-\tunknown\t-")
    sys.exit(0)


kind, pinned, repo = sys.argv[1], sys.argv[2], sys.argv[3]
pinned_sv = parse_semver(pinned)
if pinned_sv is None:
    unknown()

try:
    data = json.load(sys.stdin)
except Exception:
    unknown()

if not isinstance(data, dict):
    unknown()

if kind == "npm":
    latest = data.get("version")
    if not clean_field(latest):
        unknown()
    release_url = f"https://www.npmjs.com/package/{repo}/v/{latest}"
else:
    raw_tag = data.get("tag_name")
    if not clean_field(raw_tag) or any(ch.isspace() for ch in raw_tag):
        unknown()
    latest = raw_tag[1:] if raw_tag.startswith("v") else raw_tag
    html_url = data.get("html_url")
    if clean_field(html_url) and (
        html_url.startswith("https://") or html_url.startswith("http://")
    ):
        release_url = html_url
    else:
        release_url = f"https://github.com/{repo}/releases/tag/{raw_tag}"

latest_sv = parse_semver(latest)
if latest_sv is None:
    unknown()

order = cmp_semver(pinned_sv, latest_sv)
if order < 0:
    status = "behind"
elif order > 0:
    status = "ahead"
else:
    status = "current"

print(f"{latest}\t{status}\t{release_url}")
' "$1" "$2" "$3"
}

fm_tool_cli_latest() {
  local format=human file ids id row _id kind pinned repo _probe_args _probe_prefix
  local token gh_base npm_base encoded url json eval_out latest status release_url
  local behind=0 ahead=0 unknown=0 current=0 resolved=0 check_count=0
  local -a check_rows=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --format)
        [ "$#" -ge 2 ] || { usage >&2; return 2; }
        format=$2
        shift 2
        ;;
      --format=*)
        format=${1#--format=}
        shift
        ;;
      *)
        usage >&2
        return 2
        ;;
    esac
  done

  case "$format" in
    human|tsv) ;;
    *) usage >&2; return 2 ;;
  esac

  file=$(fm_tools_file)
  if [ ! -r "$file" ]; then
    fm_tool_err "registry $file is not readable"
    return 2
  fi
  if ! ids=$(fm_tool_ids) || [ -z "$ids" ]; then
    fm_tool_err "no tools could be read from $file"
    return 2
  fi
  command -v python3 >/dev/null 2>&1 || {
    fm_tool_err "python3 is required for fm-tool.sh latest"
    return 2
  }

  for id in $ids; do
    row=$(fm_tool_row "$id") || return 2
    IFS=$'\t' read -r _id kind pinned repo _probe_args _probe_prefix <<EOF
$row
EOF
    if [ -z "$repo" ] || [ "$repo" = "-" ]; then
      continue
    fi
    check_rows+=("$row")
    check_count=$((check_count + 1))
  done

  if [ "$check_count" -eq 0 ]; then
    fm_tool_err "no tools with an upstream release source could be read from $file"
    return 2
  fi

  token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
  gh_base=${FM_GITHUB_API_URL:-https://api.github.com}
  gh_base=${gh_base%/}
  npm_base=${FM_NPM_REGISTRY_URL:-https://registry.npmjs.org}
  npm_base=${npm_base%/}

  for row in "${check_rows[@]}"; do
    IFS=$'\t' read -r id kind pinned repo _probe_args _probe_prefix <<EOF
$row
EOF
    latest=-
    status=unknown
    release_url=-
    if [ "$kind" = npm ]; then
      if encoded=$(fm_tool_npm_encode "$repo" 2>/dev/null) \
        && json=$(fm_tool_http_get "$npm_base/$encoded/latest" 'application/json' ''); then
        eval_out=$(printf '%s' "$json" | fm_tool_eval_latest "$kind" "$pinned" "$repo") \
          || eval_out=$'-\tunknown\t-'
        IFS=$'\t' read -r latest status release_url <<EOF
$eval_out
EOF
      fi
    else
      url="$gh_base/repos/$repo/releases/latest"
      if json=$(fm_tool_http_get "$url" 'application/vnd.github+json' "$token"); then
        eval_out=$(printf '%s' "$json" | fm_tool_eval_latest "$kind" "$pinned" "$repo") \
          || eval_out=$'-\tunknown\t-'
        IFS=$'\t' read -r latest status release_url <<EOF
$eval_out
EOF
      fi
    fi

    case "$status" in
      current) current=$((current + 1)) ;;
      behind) behind=$((behind + 1)) ;;
      ahead) ahead=$((ahead + 1)) ;;
      *) status=unknown; latest=-; release_url=-; unknown=$((unknown + 1)) ;;
    esac

    if [ "$format" = tsv ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$id" "$kind" "$pinned" "$latest" "$status" "$repo" "$release_url"
    else
      case "$status" in
        current)
          printf '%s: pinned %s, latest %s (current)\n' "$id" "$pinned" "$latest"
          ;;
        behind)
          if [ "$kind" = exact ]; then
            printf '%s: pinned %s, latest %s (BEHIND; bump its tool and asset rows in bin/fm-tools.tsv)\n' \
              "$id" "$pinned" "$latest"
          else
            printf '%s: pinned %s, latest %s (BEHIND; update its %s row in bin/fm-tools.tsv)\n' \
              "$id" "$pinned" "$latest" "$kind"
          fi
          ;;
        ahead)
          printf '%s: pinned %s, latest %s (ahead of upstream)\n' "$id" "$pinned" "$latest"
          ;;
        unknown)
          printf '%s: pinned %s, latest UNKNOWN (could not read %s)\n' "$id" "$pinned" "$repo"
          ;;
      esac
    fi
  done

  printf 'fm-tool.sh: version check: %s behind, %s ahead, %s unknown, %s current\n' \
    "$behind" "$ahead" "$unknown" "$current" >&2
  resolved=$((current + behind + ahead))
  [ "$resolved" -gt 0 ] || return 2
  return 0
}

fm_tool_cli_verify_assets() {
  local root work id ids platform verified=0 failed=0
  if ! ids=$(fm_tool_ids exact) || [ -z "$ids" ]; then
    fm_tool_err "no exact pins could be read from $(fm_tools_file)"
    return 1
  fi
  # A shared TMPDIR would let another account swap the directory a download
  # lands in, so the work directory sits in the cache root, checked first.
  root=$(fm_tools_dir) || return 1
  fm_tool_private_chain "$root" || {
    fm_tool_err "$root or a directory above it is not owned by you or is writable by others; nothing verified"
    return 1
  }
  work=$(umask 077 && mktemp -d "$root/.verify.XXXXXX") || {
    fm_tool_err "cannot create a work directory in $root"
    return 1
  }
  FM_TOOL_VERIFY_WORK=$work
  trap 'rm -rf "$FM_TOOL_VERIFY_WORK"' EXIT
  for id in $ids; do
    for platform in $(fm_tool_platforms); do
      mkdir "$work/$id-$platform"
      if fm_tool_fetch "$id" "$platform" "$work/$id-$platform" > /dev/null; then
        printf '%s %s %s: archive and executable digests match\n' "$id" "$(fm_tool_version "$id")" "$platform"
        verified=$((verified + 1))
      else
        printf '%s %s %s: FAILED\n' "$id" "$(fm_tool_version "$id")" "$platform"
        failed=$((failed + 1))
      fi
      rm -rf "${work:?}/$id-$platform"
    done
  done
  printf 'fm-tool.sh: asset check: %s verified, %s failed\n' "$verified" "$failed" >&2
  [ "$failed" -eq 0 ]
}

case "${1:-}" in
  version)
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    fm_tool_version "$2"
    ;;
  path)
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    fm_tool_path "$2"
    ;;
  latest)
    shift
    fm_tool_cli_latest "$@"
    ;;
  verify-assets)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    fm_tool_cli_verify_assets
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
