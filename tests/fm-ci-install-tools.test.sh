#!/usr/bin/env bash
# Pinned CI npm tool installs owned by bin/fm-ci-install-tools.sh, plus
# consumer enforcement of verified FM_*_BIN paths against PATH shadowing.
#
# Invariant: every npm install CI runs for tasks-axi, Pi, TypeScript, or
# @types/node reads versions, package names, and the single npm-before cutoff
# strictly from bin/fm-tools.tsv, installs into a fresh private absolute prefix,
# verifies package.json + launcher realpath containment + --version probe
# before emitting any env exports, and refuses malformed registries, duplicate
# rows, non-registry specs, invalid calendar cutoffs, dirty prefixes, or
# escaped launchers.
# Authority: bin/fm-tools.tsv, npm registry package grammar, and ISO-8601 UTC
# calendar validity.
# Boundary: bin/fm-ci-install-tools.sh CLI and downstream tasks-axi / tsc
# consumers invoked under conflicting PATH entries and missing explicit paths.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INSTALLER="$ROOT/bin/fm-ci-install-tools.sh"
TOOL_CLI="$ROOT/bin/fm-tool.sh"
CUTOFF=2001-02-03T04:05:06Z

# setup: a fresh fixture with a stub npm that records invocations and populates
# the requested --prefix with realistic package.json + bin symlinks (plus
# controllable fault modes for post-install verification tests).
setup() {
  TMP=$(fm_test_tmproot fm-ci-install-tools) || fail "could not create a fixture root"
  TMP=$(cd -P -- "$TMP" && pwd -P)
  FAKEBIN=$(fm_fakebin "$TMP")
  NPM_LOG="$TMP/npm.log"
  PREFIX="$TMP/prefix"
  TOOLS_DIR="$TMP/tools-cache"
  cat > "$FAKEBIN/npm" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FAKE_NPM_LOG"
if [ "${FAKE_NPM_RC:-0}" -ne 0 ]; then
  exit "$FAKE_NPM_RC"
fi
[ "${1:-}" = install ] || exit 0
shift
prefix=
specs=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -g|--before=*) shift ;;
    --prefix) prefix=$2; shift 2 ;;
    --prefix=*) prefix=${1#--prefix=}; shift ;;
    *) specs+=("$1"); shift ;;
  esac
done
[ -n "$prefix" ] || exit 0
mkdir -p "$prefix/bin" "$prefix/lib/node_modules"
for spec in "${specs[@]}"; do
  pkg=${spec%@*}
  ver=${spec##*@}
  pkg_dir="$prefix/lib/node_modules/$pkg"
  mkdir -p "$pkg_dir/bin"
  pkg_ver=$ver
  [ -z "${FAKE_NPM_WRONG_PKG_VER:-}" ] || pkg_ver=$FAKE_NPM_WRONG_PKG_VER
  probe_ver=$ver
  [ -z "${FAKE_NPM_WRONG_PROBE_VER:-}" ] || probe_ver=$FAKE_NPM_WRONG_PROBE_VER
  case "$pkg" in
    tasks-axi)
      cat > "$pkg_dir/package.json" <<JSON
{"name":"$pkg","version":"$pkg_ver","bin":{"tasks-axi":"./bin/cli.sh"}}
JSON
      cat > "$pkg_dir/bin/cli.sh" <<EXE
#!/usr/bin/env bash
case "\${1:-}:\${2:-}" in
  --version:*) printf '%s\n' "$probe_ver" ;;
  update:--help) printf '%s\n' '--archive-body' ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv [<id>...]' ;;
  *) printf 'VERIFIED_TASKS_AXI %s\n' "\$*" ;;
esac
EXE
      chmod +x "$pkg_dir/bin/cli.sh"
      ln -s "../lib/node_modules/$pkg/bin/cli.sh" "$prefix/bin/tasks-axi"
      ;;
    @scope/pi-agent|@earendil-works/pi-coding-agent)
      cat > "$pkg_dir/package.json" <<JSON
{"name":"$pkg","version":"$pkg_ver","bin":{"pi":"./bin/pi.sh"}}
JSON
      cat > "$pkg_dir/bin/pi.sh" <<EXE
#!/usr/bin/env bash
printf '%s\n' "$probe_ver"
EXE
      chmod +x "$pkg_dir/bin/pi.sh"
      ln -s "../lib/node_modules/$pkg/bin/pi.sh" "$prefix/bin/pi"
      ;;
    typescript)
      cat > "$pkg_dir/package.json" <<JSON
{"name":"$pkg","version":"$pkg_ver","bin":{"tsc":"./bin/tsc"}}
JSON
      cat > "$pkg_dir/bin/tsc" <<EXE
#!/usr/bin/env bash
printf 'Version %s\n' "$probe_ver"
EXE
      chmod +x "$pkg_dir/bin/tsc"
      if [ -n "${FAKE_NPM_ESCAPE_LAUNCHER:-}" ]; then
        cat > "$FAKE_NPM_ESCAPE_LAUNCHER" <<EXE
#!/usr/bin/env bash
printf 'Version %s\n' "$probe_ver"
EXE
        chmod +x "$FAKE_NPM_ESCAPE_LAUNCHER"
        ln -s "$FAKE_NPM_ESCAPE_LAUNCHER" "$prefix/bin/tsc"
      elif [ "${FAKE_NPM_WRONG_TARGET:-0}" = 1 ]; then
        cat > "$pkg_dir/bin/other" <<EXE
#!/usr/bin/env bash
printf 'Version %s\n' "$probe_ver"
EXE
        chmod +x "$pkg_dir/bin/other"
        ln -s "../lib/node_modules/$pkg/bin/other" "$prefix/bin/tsc"
      else
        ln -s "../lib/node_modules/$pkg/bin/tsc" "$prefix/bin/tsc"
      fi
      ;;
    @types/node)
      cat > "$pkg_dir/package.json" <<JSON
{"name":"$pkg","version":"$pkg_ver"}
JSON
      ;;
  esac
done
SH
  chmod +x "$FAKEBIN/npm"
}

write_registry() {
  printf '%s\n' "$@" > "$TMP/fm-tools.tsv"
}

good_registry() {
  write_registry \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')" \
    "$(printf 'tool\tpi\tnpm\t4.5.6\t@scope/pi-agent\t--version\t-')" \
    "$(printf 'tool\ttypescript\tnpm\t7.8.9\ttypescript\t--version\tVersion')" \
    "$(printf 'tool\ttypes-node\tnpm\t22.19.19\t@types/node\t-\t-')"
}

run_installer() {
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" bash "$INSTALLER" "$@" 2>&1) || RC=$?
}

npm_calls() {
  [ -f "$NPM_LOG" ] && cat "$NPM_LOG"
}

assert_refused() {
  [ "$RC" -eq 2 ] || fail "$1: expected a refusal (exit 2), got exit $RC: $OUT"
  [ ! -s "$NPM_LOG" ] || fail "$1: npm ran anyway: $(npm_calls)"
}

test_installs_exact_specs_and_emits_verified_env() {
  local env_file gh_env install_line verify_line print_out
  setup
  good_registry
  env_file="$TMP/out.env"
  gh_env="$TMP/github.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" GITHUB_ENV="$gh_env" \
    bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" --github-env \
    tasks-axi pi typescript types-node 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "pinned install exited $RC: $OUT"
  install_line=$(npm_calls | sed -n 1p)
  [ "$install_line" = "install -g --prefix $PREFIX --before=$CUTOFF tasks-axi@1.2.3 @scope/pi-agent@4.5.6 typescript@7.8.9 @types/node@22.19.19" ] \
    || fail "unexpected npm install line: $install_line"
  verify_line=$(npm_calls | sed -n 2p)
  [ "$verify_line" = "ls -g --prefix $PREFIX --depth 0 tasks-axi @scope/pi-agent typescript @types/node" ] \
    || fail "unexpected npm ls line: $verify_line"
  assert_contains "$(cat "$env_file")" "FM_TASKS_AXI_BIN=$PREFIX/bin/tasks-axi" "missing FM_TASKS_AXI_BIN in env-file"
  assert_contains "$(cat "$env_file")" "FM_PI_BIN=$PREFIX/bin/pi" "missing FM_PI_BIN in env-file"
  assert_contains "$(cat "$env_file")" "FM_PI_PACKAGE_DIR=$PREFIX/lib/node_modules/@scope/pi-agent" "missing FM_PI_PACKAGE_DIR in env-file"
  assert_contains "$(cat "$env_file")" "FM_TSC_BIN=$PREFIX/bin/tsc" "missing FM_TSC_BIN in env-file"
  assert_contains "$(cat "$env_file")" "FM_TYPES_NODE_DIR=$PREFIX/lib/node_modules/@types/node" "missing FM_TYPES_NODE_DIR in env-file"
  cmp -s "$env_file" "$gh_env" || fail "--github-env and --env-file outputs differed"

  # --print-env prints only shell exports to stdout (safe to eval).
  PREFIX2="$TMP/prefix2"
  print_out=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" bash "$INSTALLER" --prefix "$PREFIX2" --print-env tasks-axi 2>/dev/null) \
    || fail "--print-env install failed"
  [ "$print_out" = "export FM_TASKS_AXI_BIN='$PREFIX2/bin/tasks-axi'" ] \
    || fail "unexpected --print-env stdout: $print_out"
  pass "installs exact pinned specs into fresh private prefix, verifies packages/launchers/probes, and emits env exports"
}

test_default_local_prefix_is_fresh_private_under_tools_dir() {
  local print_out dir mode
  setup
  good_registry
  print_out=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" bash "$INSTALLER" --print-env tasks-axi 2>/dev/null) \
    || fail "default local-prefix install failed"
  eval "$print_out"
  case "${FM_TASKS_AXI_BIN:-}" in
    "$TOOLS_DIR"/npm/install.*/bin/tasks-axi) ;;
    *) fail "default local install did not use a fresh dir under fm_tools_dir/npm: ${FM_TASKS_AXI_BIN:-}" ;;
  esac
  dir=$(dirname "$(dirname "$FM_TASKS_AXI_BIN")")
  mode=$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 0777' "$dir")
  [ "$mode" = 700 ] || fail "default local npm prefix is not mode 700: $mode"
  pass "default local install creates a fresh mode-0700 prefix under fm_tools_dir/npm"
}

test_refuses_unpinned_duplicate_and_non_registry_specs() {
  local version pkg
  for version in latest next '^1.2.3' '~1.2.3' 1.x 1.2 '>=1.0.0' '*' 1.2.3-rc.1 v1.2.3; do
    setup
    write_registry \
      "$(printf 'npm-before\t%s' "$CUTOFF")" \
      "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')" \
      "$(printf 'tool\tpi\tnpm\t%s\t@scope/pi-agent\t--version\t-' "$version")"
    run_installer --prefix "$PREFIX" pi
    assert_contains "$OUT" "@scope/pi-agent" "refusal of '$version' did not name the package"
    assert_refused "unpinned spec '$version'"
  done

  # Unrequested unpinned tool is still refused.
  setup
  write_registry \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')" \
    "$(printf 'tool\ttypescript\tnpm\tlatest\ttypescript\t--version\tVersion')"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "unrequested unpinned entry"

  # Duplicate tool row across kinds (e.g. npm + floor) must be refused.
  setup
  write_registry \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')" \
    "$(printf 'tool\ttasks-axi\tfloor\t1.2.3\ttasks-axi\t--version\t-')"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "duplicate tool row across kinds"

  # Malformed tool row field count (only 6 fields) must be refused.
  setup
  write_registry \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version')"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "short tool row"

  # Non-registry npm package specifiers (URLs, git refs, local paths, uppercase).
  for pkg in \
    'https://evil.example/pkg.tgz' \
    'git+https://github.com/org/repo.git' \
    'file:../local-pkg' \
    'owner/repo' \
    './local-pkg' \
    '/abs/pkg' \
    '../escape' \
    'BadUpperCase'
  do
    setup
    write_registry \
      "$(printf 'npm-before\t%s' "$CUTOFF")" \
      "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\t%s\t--version\t-' "$pkg")"
    run_installer --prefix "$PREFIX" tasks-axi
    assert_refused "non-registry package specifier '$pkg'"
  done
  pass "refuses unpinned versions, duplicate rows across kinds, short rows, and non-registry package specs before npm runs"
}

test_refuses_missing_duplicate_or_invalid_calendar_cutoff() {
  local cutoff
  setup
  write_registry "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "missing npm-before"

  setup
  write_registry \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'npm-before\t%s' "$CUTOFF")" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "duplicate npm-before"

  for cutoff in \
    2001-02-03 \
    yesterday \
    2001-02-03T04:05:06 \
    2026-13-01T00:00:00Z \
    2026-02-30T00:00:00Z \
    2026-02-29T00:00:00Z \
    2026-04-31T00:00:00Z \
    2026-01-01T24:00:00Z \
    ''
  do
    setup
    write_registry \
      "$(printf 'npm-before\t%s' "$cutoff")" \
      "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')"
    run_installer --prefix "$PREFIX" tasks-axi
    assert_refused "invalid calendar cutoff '$cutoff'"
  done
  # Leap year 2024-02-29 is valid and accepted.
  setup
  write_registry \
    "$(printf 'npm-before\t2024-02-29T23:59:59Z')" \
    "$(printf 'tool\ttasks-axi\tnpm\t1.2.3\ttasks-axi\t--version\t-')"
  run_installer --prefix "$PREFIX" tasks-axi
  [ "$RC" -eq 0 ] || fail "valid leap-day cutoff was refused ($RC): $OUT"
  pass "refuses missing, duplicate, or invalid-calendar npm-before cutoffs while accepting valid leap dates"
}

test_refuses_dirty_relative_symlink_and_shared_prefixes() {
  setup
  good_registry
  # Relative prefix refused.
  run_installer --prefix relative/prefix tasks-axi
  assert_refused "relative prefix"

  # Dirty / non-empty prefix refused (including dotfiles).
  mkdir -p "$PREFIX"
  : > "$PREFIX/.stale"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_contains "$OUT" "not empty" "dirty-prefix refusal did not explain why"
  assert_refused "dirty prefix"

  # Symlink prefix refused.
  rm -rf "$PREFIX"
  mkdir -p "$TMP/real-target"
  ln -s "$TMP/real-target" "$PREFIX"
  run_installer --prefix "$PREFIX" tasks-axi
  assert_refused "symlink prefix"

  # Other-writable prefix refused.
  rm -f "$PREFIX"
  mkdir -p "$PREFIX"
  chmod 0777 "$PREFIX"
  run_installer --prefix "$PREFIX" tasks-axi
  chmod 0755 "$PREFIX"
  assert_refused "other-writable prefix"

  # Unknown tool, empty request, and --github-env without GITHUB_ENV refused.
  rm -rf "$PREFIX"
  run_installer --prefix "$PREFIX" tasks-axi left-pad
  assert_contains "$OUT" "left-pad" "unknown-tool refusal did not name it"
  assert_refused "unknown tool"
  run_installer --prefix "$PREFIX"
  assert_refused "empty request"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" env -u GITHUB_ENV bash "$INSTALLER" --prefix "$PREFIX" --github-env tasks-axi 2>&1) || RC=$?
  assert_refused "--github-env with unset GITHUB_ENV"
  pass "refuses relative, non-empty, symlinked, or other-writable prefixes and bad invocations before npm runs"
}

test_refuses_escaped_launcher_wrong_metadata_and_bad_probe_without_emitting_env() {
  local env_file
  # 1. Escaped symlink launcher outside package directory.
  setup
  good_registry
  env_file="$TMP/should-not-exist.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" FAKE_NPM_ESCAPE_LAUNCHER="$TMP/escaped-tsc" \
    bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" tasks-axi typescript 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "escaped launcher expected exit 1, got $RC: $OUT"
  assert_contains "$OUT" "resolves outside" "escaped launcher refusal did not explain containment failure"
  [ ! -e "$env_file" ] || fail "escaped launcher emitted env-file before verification completed"

  # 2. Launcher pointing to a different script than package.json bin target.
  setup
  good_registry
  env_file="$TMP/wrong-target.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" FAKE_NPM_WRONG_TARGET=1 \
    bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" typescript 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "wrong bin target expected exit 1, got $RC: $OUT"
  [ ! -e "$env_file" ] || fail "wrong bin target emitted env-file"

  # 3. package.json version mismatch.
  setup
  good_registry
  env_file="$TMP/wrong-pkg-ver.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" FAKE_NPM_WRONG_PKG_VER=9.9.9 \
    bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" tasks-axi 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "package.json version mismatch expected exit 1, got $RC: $OUT"
  [ ! -e "$env_file" ] || fail "package.json mismatch emitted env-file"

  # 4. --version probe mismatch.
  setup
  good_registry
  env_file="$TMP/wrong-probe-ver.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" FAKE_NPM_WRONG_PROBE_VER=0.0.1 \
    bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" tasks-axi 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "probe mismatch expected exit 1, got $RC: $OUT"
  [ ! -e "$env_file" ] || fail "probe mismatch emitted env-file"

  # 5. npm failure exits with npm's status and emits no env-file.
  setup
  good_registry
  env_file="$TMP/npm-fail.env"
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FAKE_NPM_RC=7 FM_TOOLS_FILE="$TMP/fm-tools.tsv" \
    FM_TOOLS_DIR="$TOOLS_DIR" bash "$INSTALLER" --prefix "$PREFIX" --env-file "$env_file" tasks-axi 2>&1) || RC=$?
  [ "$RC" -eq 7 ] || fail "npm failure expected exit 7, got $RC: $OUT"
  [ ! -e "$env_file" ] || fail "npm failure emitted env-file"
  pass "refuses escaped launchers, undeclared targets, version/probe mismatches, and npm failures without emitting env exports"
}

test_real_registry_install_and_fm_tool_path_refuses_npm() {
  local install_line out rc
  setup
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_TOOLS_DIR="$TOOLS_DIR" \
    bash "$INSTALLER" --prefix "$PREFIX" tasks-axi pi typescript types-node 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "real bin/fm-tools.tsv install was refused ($RC): $OUT"
  install_line=$(npm_calls | sed -n 1p)
  assert_contains "$install_line" "tasks-axi@$("$TOOL_CLI" version tasks-axi)" "real registry did not install pinned tasks-axi"
  assert_contains "$install_line" "@earendil-works/pi-coding-agent@$("$TOOL_CLI" version pi)" "real registry did not install pinned pi"
  assert_contains "$install_line" "typescript@$("$TOOL_CLI" version typescript)" "real registry did not install pinned typescript"
  assert_contains "$install_line" "@types/node@$("$TOOL_CLI" version types-node)" "real registry did not install pinned types-node"

  # fm-tool.sh path must clearly refuse npm tools.
  rc=0
  out=$(bash "$TOOL_CLI" path tasks-axi 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-tool.sh path accepted npm tool tasks-axi"
  assert_contains "$out" "bin/fm-ci-install-tools.sh" "npm tool refusal did not direct caller to fm-ci-install-tools.sh"
  pass "real bin/fm-tools.tsv installs exact npm releases and fm-tool.sh path refuses npm rows clearly"
}

test_consumers_honor_verified_bins_over_conflicting_path_and_fail_closed() {
  local shadow home good_tx out rc floor
  setup
  floor=$("$TOOL_CLI" version tasks-axi)
  shadow="$TMP/shadow-bin"
  mkdir -p "$shadow" "$TMP/verified-bin"
  cat > "$shadow/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'WRONG_SHADOW_TASKS_AXI\n' >&2
exit 99
SH
  cat > "$shadow/tsc" <<'SH'
#!/usr/bin/env bash
printf 'WRONG_SHADOW_TSC\n' >&2
exit 99
SH
  good_tx="$TMP/verified-bin/tasks-axi"
  cat > "$good_tx" <<SH
#!/usr/bin/env bash
case "\${1:-}:\${2:-}" in
  --version:*) printf '%s\n' '$floor' ;;
  update:--help) printf '%s\n' '--archive-body' ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv [<id>...]' ;;
  list:*) printf 'count: 0\ntasks[0]{id,state,kind,repo,title,blocked_by,hold_kind,hold_reason}:\n' ;;
  ready:*) printf 'count: 0\nready[0]{id,state,kind,repo,title}:\n' ;;
  show:*) printf 'task:\n  id: demo\n  state: queued\n' ;;
  *) printf 'VERIFIED_TASKS_AXI %s\n' "\$*" ;;
esac
SH
  chmod +x "$shadow/tasks-axi" "$shadow/tsc" "$good_tx"

  home="$TMP/home"
  mkdir -p "$home/data" "$home/config" "$home/state"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  # With conflicting wrong tasks-axi earlier on PATH, FM_TASKS_AXI_BIN wins across
  # fm-tasks-axi.sh and fm-backlog-transition-lib.sh (row_show + row_states).
  out=$(PATH="$shadow:$PATH" FM_TASKS_AXI_BIN="$good_tx" FM_HOME="$home" \
    bash "$ROOT/bin/fm-tasks-axi.sh" probe-arg 2>&1) || fail "fm-tasks-axi.sh did not use FM_TASKS_AXI_BIN: $out"
  assert_contains "$out" "VERIFIED_TASKS_AXI probe-arg" "fm-tasks-axi.sh bypassed FM_TASKS_AXI_BIN"
  assert_not_contains "$out" "WRONG_SHADOW_TASKS_AXI" "fm-tasks-axi.sh ran PATH shadow"

  out=$(PATH="$shadow:$PATH" FM_TASKS_AXI_BIN="$good_tx" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"
    . "$1/bin/fm-backlog-transition-lib.sh"
    fm_tasks_axi_compatible || exit 11
    fm_backlog_row_show "$2/data" demo || exit 12
    fm_backlog_row_states "$2/data" || exit 13
  ' _ "$ROOT" "$home" 2>&1) || fail "backlog-transition-lib failed under shadowed PATH: $out"
  assert_contains "$out" "state: queued" "fm_backlog_row_show did not use FM_TASKS_AXI_BIN"
  assert_not_contains "$out" "WRONG_SHADOW_TASKS_AXI" "transition-lib ran PATH shadow"

  # Missing explicit FM_TASKS_AXI_BIN fails closed even when tasks-axi exists on PATH.
  rc=0
  out=$(PATH="$TMP/verified-bin:$PATH" FM_TASKS_AXI_BIN="$TMP/nonexistent-tasks-axi" FM_HOME="$home" \
    bash "$ROOT/bin/fm-tasks-axi.sh" list 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "missing FM_TASKS_AXI_BIN fell back to PATH (rc=$rc): $out"

  # Missing explicit FM_TSC_BIN and unset FM_TSC_BIN in CI both fail closed in fm-pi-primary-types.test.sh
  # even when a tsc executable exists on PATH.
  rc=0
  out=$(PATH="$shadow:$PATH" FM_TSC_BIN="$TMP/nonexistent-tsc" \
    bash "$ROOT/tests/fm-pi-primary-types.test.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "missing FM_TSC_BIN fell back to PATH: $out"
  assert_contains "$out" "FM_TSC_BIN is not executable" "missing FM_TSC_BIN did not explain refusal"

  rc=0
  out=$(PATH="$shadow:$PATH" env -u FM_TSC_BIN CI=true \
    bash "$ROOT/tests/fm-pi-primary-types.test.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "CI with unset FM_TSC_BIN fell back to ambient PATH tsc or skipped: $out"
  assert_contains "$out" "Pi extension typecheck prerequisite not found" "CI missing FM_TSC_BIN did not preserve wrong-lane diagnostic"
  pass "consumers use verified FM_*_BIN over conflicting PATH binaries and fail closed on missing explicit paths"
}

fm_test_run_cases \
  test_installs_exact_specs_and_emits_verified_env \
  test_default_local_prefix_is_fresh_private_under_tools_dir \
  test_refuses_unpinned_duplicate_and_non_registry_specs \
  test_refuses_missing_duplicate_or_invalid_calendar_cutoff \
  test_refuses_dirty_relative_symlink_and_shared_prefixes \
  test_refuses_escaped_launcher_wrong_metadata_and_bad_probe_without_emitting_env \
  test_real_registry_install_and_fm_tool_path_refuses_npm \
  test_consumers_honor_verified_bins_over_conflicting_path_and_fail_closed \
  -- "$@"
