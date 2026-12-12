#!/usr/bin/env bash
# bin/fm-tool.sh verify-assets and latest, and the platform names the
# registry uses. tests/fm-tool-helpers.sh owns the fixtures.
# shellcheck source=tests/fm-tool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-tool-helpers.sh"

test_verify_assets_checks_every_platform() {
  local w out rc other
  w=$(fm_tool_test_world verify-assets)
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 5.1.0 actionlint tar.gz actionlint
  # Every platform's row names this platform's fixture archive, which the stub
  # serves by name, so all of them can be verified offline.
  for other in $(fm_tool_platforms); do
    [ "$other" != "$PLATFORM" ] || continue
    awk -F '\t' -v OFS='\t' -v p="$PLATFORM" -v o="$other" '$1 == "asset" && $3 == p { $3 = o; print }' \
      "$w/fm-tools.tsv" >> "$w/other-platforms"
  done
  cat "$w/other-platforms" >> "$w/fm-tools.tsv"
  : > "$w/marks/runs"
  # A case-local TMPDIR, with an apostrophe, holds verify-assets' downloads.
  mkdir -p "$w/it's tmp"
  local TMPDIR="$w/it's tmp"
  export TMPDIR
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || fail "verify-assets refused matching assets: $out"
  [ -z "$(ls -A "$TMPDIR")" ] || fail "verify-assets left its download directory: $(ls -A "$TMPDIR")"
  assert_contains "$out" "8 verified, 0 failed" "verify-assets did not check both tools on all four platforms"
  [ "$(grep -c . "$w/curl.log")" = 8 ] || fail "verify-assets did not download each asset once"
  # One platform's executable digest is wrong, and another platform has no row.
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "actionlint" && $3 == "darwin-x86_64" { next }
    $1 == "asset" && $2 == "shellcheck" && $3 == "linux-aarch64" { $9 = sprintf("%064d", 0) } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "verify-assets passed a wrong digest and a missing platform (rc $rc): $out"
  assert_contains "$out" "shellcheck 5.0.0 linux-aarch64: FAILED" "the wrong executable digest was not reported"
  assert_contains "$out" "executable digest mismatch" "the wrong digest's cause was not named"
  assert_contains "$out" "actionlint 5.1.0 darwin-x86_64: FAILED" "the missing platform row was not reported"
  assert_contains "$out" "6 verified, 2 failed" "verify-assets stopped at the first failure"
  # A second row for one tool and platform, even one with matching digests,
  # would shadow or be shadowed silently.
  awk -F '\t' '$1 == "asset" && $2 == "shellcheck" && $3 == "darwin-aarch64"' "$w/fm-tools.tsv" > "$w/dup"
  cat "$w/dup" >> "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "verify-assets passed a duplicate asset row: $out"
  assert_contains "$out" "has more than one row" "the duplicate asset row was not named"
  awk -F '\t' '$1 == "tool" && $2 == "actionlint"' "$w/fm-tools.tsv" > "$w/dup"
  cat "$w/dup" >> "$w/fm-tools.tsv"
  out=$(fm_tool_in "$w" "$TOOL" version actionlint 2>&1) && fail "a duplicate tool row was accepted: $out"
  assert_contains "$out" "tool 'actionlint' has more than one row" "the duplicate tool row was not named"
  [ ! -s "$w/marks/runs" ] || fail "verify-assets ran a downloaded executable"
  [ -z "$(find "$w/cache" -mindepth 1)" ] || fail "verify-assets wrote to the tool cache"
  [ -z "$(ls -A "$TMPDIR")" ] || fail "a failing verify-assets left its download directory: $(ls -A "$TMPDIR")"
  pass "verify-assets checks both digests of every tool on every platform, reports each failure without stopping, and runs and caches nothing"
}

# verify-assets with a TMPDIR that every account can write and rename in:
# while a download is held open nothing of it is in TMPDIR, so no other
# account can swap the directory it lands in; a cache root others can write is
# refused before any download.
VERIFY_SHARED_WORLD=
fm_tool_verify_download_in_flight() {
  [ -s "$VERIFY_SHARED_WORLD/curl.log" ]
}
test_verify_assets_stays_out_of_a_shared_tmpdir() {
  local w pid rc held work mode out other
  w=$(fm_tool_test_world verify-shared)
  VERIFY_SHARED_WORLD=$w
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  for other in $(fm_tool_platforms); do
    [ "$other" != "$PLATFORM" ] || continue
    awk -F '\t' -v OFS='\t' -v p="$PLATFORM" -v o="$other" '$1 == "asset" && $3 == p { $3 = o; print }' \
      "$w/fm-tools.tsv" >> "$w/other-platforms"
  done
  cat "$w/other-platforms" >> "$w/fm-tools.tsv"
  mkdir -p "$w/shared"
  chmod 0777 "$w/shared"
  rm -f "$w/gate"
  TMPDIR="$w/shared" FM_STUB_CURL_GATE="$w/gate" fm_tool_in "$w" "$TOOL" verify-assets > "$w/out" 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- fm_tool_verify_download_in_flight \
    || { : > "$w/gate"; fail "verify-assets never started a download: $(cat "$w/out")"; }
  held=$(find "$w/shared" -mindepth 1)
  work=$(find "$w/cache" -maxdepth 1 -name '.verify.*' -type d)
  mode=$([ -z "$work" ] || perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$work")
  : > "$w/gate"
  rc=0
  wait "$pid" || rc=$?
  chmod 0755 "$w/shared"
  [ -z "$held" ] || fail "verify-assets downloaded into the shared TMPDIR: $held"
  [ -n "$work" ] || fail "verify-assets held no work directory in the cache root"
  [ "$mode" = 700 ] || fail "the verify work directory is not private: mode $mode"
  [ "$rc" -eq 0 ] || fail "verify-assets refused a matching asset (rc $rc): $(cat "$w/out")"
  [ -z "$(find "$w/cache" -name '.verify.*')" ] || fail "verify-assets left its work directory"
  : > "$w/curl.log"
  chmod 0777 "$w/cache"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  chmod 0755 "$w/cache"
  [ "$rc" -eq 1 ] || fail "verify-assets accepted a cache root others can write (rc $rc): $out"
  assert_contains "$out" "nothing verified" "the refused cache root was not named"
  [ ! -s "$w/curl.log" ] || fail "verify-assets downloaded under a cache root others can write"
  pass "verify-assets downloads only into a private directory under the checked cache root, never a shared TMPDIR"
}

test_platform_mapping() {
  local w fakebin pair out rc
  w=$(fm_tool_test_world platform)
  fakebin="$w/uname-bin"
  mkdir -p "$fakebin"
  # shellcheck disable=SC2016 # The generated stub, not this test, expands its variables.
  printf '#!/usr/bin/env bash\ncase "$1" in -s) printf "%%s\\n" "$FM_UNAME_S" ;; -m) printf "%%s\\n" "$FM_UNAME_M" ;; esac\n' \
    > "$fakebin/uname"
  chmod +x "$fakebin/uname"
  for pair in Linux:x86_64:linux-x86_64 Linux:amd64:linux-x86_64 Linux:aarch64:linux-aarch64 \
    Linux:arm64:linux-aarch64 Darwin:x86_64:darwin-x86_64 Darwin:arm64:darwin-aarch64; do
    IFS=: read -r s m want <<EOF
$pair
EOF
    out=$(PATH="$fakebin:$PATH" FM_UNAME_S=$s FM_UNAME_M=$m bash -c '. "$1"; fm_tool_platform' _ "$ROOT/bin/fm-tools-lib.sh")
    [ "$out" = "$want" ] || fail "$s $m mapped to $out, not $want"
  done
  fm_tool_publish "$w" shellcheck 9.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  for pair in FreeBSD:x86_64 Linux:riscv64; do
    IFS=: read -r s m <<EOF
$pair
EOF
    rc=0
    out=$(PATH="$fakebin:$w/fakebin:$PATH" FM_UNAME_S=$s FM_UNAME_M=$m FM_TOOLS_FILE="$w/fm-tools.tsv" \
      FM_TOOLS_DIR="$w/cache" FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" \
      "$TOOL" path shellcheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$s $m was accepted"
    assert_contains "$out" "unsupported platform" "$s $m refusal did not name the platform"
  done
  [ ! -s "$w/curl.log" ] || fail "an unsupported platform reached a download"
  pass "uname aliases map to the four platforms, and an unsupported one refuses before any download"
}

test_verify_assets_checks_only_exact_pins_in_mixed_registry() {
  local w out rc other
  w=$(fm_tool_test_world verify-mixed)
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" herdr 0.7.4 herdr raw -
  for other in $(fm_tool_platforms); do
    [ "$other" != "$PLATFORM" ] || continue
    awk -F '\t' -v OFS='\t' -v p="$PLATFORM" -v o="$other" '$1 == "asset" && $3 == p { $3 = o; print }' \
      "$w/fm-tools.tsv" >> "$w/other-platforms"
  done
  # Non-exact rows carry no asset rows and must not break verify-assets.
  {
    cat "$w/other-platforms"
    printf 'tool\therdr-presentation\tfloor\t0.8.0\togulcancelik/herdr\t--version\therdr\n'
    printf 'tool\ttreehouse-lease\tfloor\t3.1.7-fm\t-\t--version\tv\n'
    printf 'tool\tpi-coding-agent\tnpm\t0.67.68\t@earendil-works/pi-coding-agent\t--version\t-\n'
    printf 'tool\tjq\tverified\t1.7.1\tjqlang/jq\t--version\t-\n'
  } >> "$w/fm-tools.tsv"
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || fail "verify-assets failed on mixed registry: $out"
  assert_contains "$out" "8 verified, 0 failed" "verify-assets did not check only exact pins (including raw)"
  # path on a floor row fails naming the tool and its kind.
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path herdr-presentation 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "path accepted floor row herdr-presentation: $out"
  assert_contains "$out" "tool 'herdr-presentation' has kind 'floor'" "floor path refusal did not name tool and kind"
  # Removing one exact platform asset must still fail in the mixed registry.
  awk -F '\t' '!($1 == "asset" && $2 == "shellcheck" && $3 == "linux-aarch64")' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "verify-assets accepted a missing exact asset in a mixed registry (rc $rc): $out"
  assert_contains "$out" "shellcheck 5.0.0 linux-aarch64: FAILED" "missing exact asset was not reported"
  assert_contains "$out" "7 verified, 1 failed" "missing exact asset failure count was wrong"
  pass "verify-assets ignores floor/npm/verified rows while verifying exact archive+raw pins and rejecting missing exact assets"
}

test_latest_reports_statuses_tsv_semver_and_npm() {
  local w out err_out rc
  w=$(fm_tool_test_world latest)
  fm_tool_publish "$w" shellcheck 1.2.3 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 4.5.6 actionlint tar.gz actionlint
  printf '{"tag_name":"v1.2.3","html_url":"https://github.com/fixture/shellcheck/releases/tag/custom-v1.2.3"}\n' \
    > "$w/store/latest-fixture-shellcheck.json"
  printf '{"tag_name":"v4.5.6"}\n' > "$w/store/latest-fixture-actionlint.json"

  # All current: human format exits 0.
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "current pins exited $rc: $out"
  assert_contains "$out" "shellcheck: pinned 1.2.3, latest 1.2.3 (current)" "current was not reported"

  # Behind: exit-1-on-behind is retired; latest exits 0 when tools resolve.
  printf '{"tag_name":"v1.3.0"}\n' > "$w/store/latest-fixture-shellcheck.json"
  rc=0
  out=$(GH_TOKEN=secret-tok FM_STUB_CURL_HEADER_LOG="$w/headers.log" fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a behind pin exited $rc (expected 0): $out"
  assert_contains "$out" "shellcheck: pinned 1.2.3, latest 1.3.0 (BEHIND; bump its tool and asset rows in bin/fm-tools.tsv)" \
    "behind was not reported with the registry to bump"
  grep -qx 'Authorization: Bearer secret-tok' "$w/headers.log" \
    || fail "GH_TOKEN Authorization header was not sent to GitHub API: $(cat "$w/headers.log")"

  # Mixed resolved + unknown exits 0, while preserving raw tag_name in fallback URL and html_url when present.
  rm "$w/store/latest-fixture-actionlint.json"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest --format tsv 2>"$w/latest.err") || rc=$?
  [ "$rc" -eq 0 ] || fail "mixed resolved+unknown exited $rc: $out $(cat "$w/latest.err")"
  assert_contains "$out" "$(printf 'shellcheck\texact\t1.2.3\t1.3.0\tbehind\tfixture/shellcheck\thttps://github.com/fixture/shellcheck/releases/tag/v1.3.0')" \
    "TSV row did not preserve raw tag_name fallback URL"
  assert_contains "$out" "$(printf 'actionlint\texact\t4.5.6\t-\tunknown\tfixture/actionlint\t-')" \
    "unknown TSV row did not use '-' placeholders"

  # When html_url is present, TSV uses html_url instead of fallback.
  printf '{"tag_name":"v1.3.0","html_url":"https://github.com/fixture/shellcheck/releases/tag/explicit-v1.3.0"}\n' \
    > "$w/store/latest-fixture-shellcheck.json"
  out=$(fm_tool_in "$w" "$TOOL" latest --format tsv 2>/dev/null) || fail "latest --format tsv failed"
  assert_contains "$out" "$(printf 'shellcheck\texact\t1.2.3\t1.3.0\tbehind\tfixture/shellcheck\thttps://github.com/fixture/shellcheck/releases/tag/explicit-v1.3.0')" \
    "TSV row did not prefer html_url"

  # All tools unknown -> exit 2.
  rm "$w/store/latest-fixture-shellcheck.json"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest --format tsv 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "all-unknown lookup exited $rc (expected 2): $out"

  # SemVer 2.0.0 precedence (prerelease, build metadata, older latest, malformed) + scoped npm on the wire + '-' skipped.
  cat > "$w/fm-tools.tsv" <<'TSV'
tool	th-pre	floor	3.1.7-fm.8759019	fixture/th-pre	--version	-
tool	th-rel	floor	3.1.7	fixture/th-rel	--version	-
tool	pre-num	floor	1.0.0-alpha.2	fixture/pre-num	--version	-
tool	pre-type	floor	1.0.0-1	fixture/pre-type	--version	-
tool	build-tie	verified	1.2.3+build.1	fixture/build-tie	--version	-
tool	ahead-pin	exact	2.0.0	fixture/ahead-pin	--version	-
tool	bad-tag	exact	1.0.0	fixture/bad-tag	--version	-
tool	no-upstream	floor	1.0.0	-	--version	-
tool	scoped-pkg	npm	0.67.68	@scope/pkg	--version	-
TSV
  printf '{"tag_name":"v3.1.7"}\n' > "$w/store/latest-fixture-th-pre.json"
  printf '{"tag_name":"v3.1.7-fm.8759019"}\n' > "$w/store/latest-fixture-th-rel.json"
  printf '{"tag_name":"v1.0.0-alpha.10"}\n' > "$w/store/latest-fixture-pre-num.json"
  printf '{"tag_name":"v1.0.0-alpha"}\n' > "$w/store/latest-fixture-pre-type.json"
  printf '{"tag_name":"v1.2.3+build.99"}\n' > "$w/store/latest-fixture-build-tie.json"
  printf '{"tag_name":"v1.9.0"}\n' > "$w/store/latest-fixture-ahead-pin.json"
  printf '{"tag_name":"not-a-semver"}\n' > "$w/store/latest-fixture-bad-tag.json"
  printf '{"version":"0.68.0"}\n' > "$w/store/npm-@scope%2Fpkg.json"
  : > "$w/curl.log"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest --format tsv 2>"$w/semver.err") || rc=$?
  [ "$rc" -eq 0 ] || fail "SemVer+npm latest exited $rc: $out $(cat "$w/semver.err")"
  assert_contains "$out" "$(printf 'th-pre\tfloor\t3.1.7-fm.8759019\t3.1.7\tbehind\tfixture/th-pre\thttps://github.com/fixture/th-pre/releases/tag/v3.1.7')" \
    "prerelease < release was not detected as behind"
  assert_contains "$out" "$(printf 'th-rel\tfloor\t3.1.7\t3.1.7-fm.8759019\tahead\tfixture/th-rel\thttps://github.com/fixture/th-rel/releases/tag/v3.1.7-fm.8759019')" \
    "release > prerelease was not detected as ahead"
  assert_contains "$out" "$(printf 'pre-num\tfloor\t1.0.0-alpha.2\t1.0.0-alpha.10\tbehind\tfixture/pre-num\thttps://github.com/fixture/pre-num/releases/tag/v1.0.0-alpha.10')" \
    "numeric prerelease comparison failed (2 vs 10)"
  assert_contains "$out" "$(printf 'pre-type\tfloor\t1.0.0-1\t1.0.0-alpha\tbehind\tfixture/pre-type\thttps://github.com/fixture/pre-type/releases/tag/v1.0.0-alpha')" \
    "numeric < alphanumeric prerelease comparison failed"
  assert_contains "$out" "$(printf 'build-tie\tverified\t1.2.3+build.1\t1.2.3+build.99\tcurrent\tfixture/build-tie\thttps://github.com/fixture/build-tie/releases/tag/v1.2.3+build.99')" \
    "build-metadata tie did not resolve as current"
  assert_contains "$out" "$(printf 'ahead-pin\texact\t2.0.0\t1.9.0\tahead\tfixture/ahead-pin\thttps://github.com/fixture/ahead-pin/releases/tag/v1.9.0')" \
    "older upstream release did not resolve as ahead"
  assert_contains "$out" "$(printf 'bad-tag\texact\t1.0.0\t-\tunknown\tfixture/bad-tag\t-')" \
    "malformed tag did not resolve as unknown"
  assert_contains "$out" "$(printf 'scoped-pkg\tnpm\t0.67.68\t0.68.0\tbehind\t@scope/pkg\thttps://www.npmjs.com/package/@scope/pkg/v/0.68.0')" \
    "scoped npm row was not emitted with npmjs package URL"
  case "$out" in
    *no-upstream*) fail "tool with release-repo '-' should have been skipped: $out" ;;
  esac
  grep -qx 'https://registry.npmjs.org/@scope%2Fpkg/latest' "$w/curl.log" \
    || fail "scoped npm wire request was not URL-encoded to /@scope%2Fpkg/latest: $(cat "$w/curl.log")"

  # Empty, missing, and invalid args all exit 2.
  : > "$w/fm-tools.tsv"
  rc=0
  err_out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an empty registry exited $rc: $err_out"
  rm "$w/fm-tools.tsv"
  rc=0
  err_out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a missing registry exited $rc: $err_out"
  rc=0
  err_out=$(fm_tool_in "$w" "$TOOL" latest --format bogus 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "invalid --format exited $rc: $err_out"
  pass "fm-tool.sh latest supports TSV/human formats, SemVer 2.0.0 precedence, raw tag fallback URLs, scoped npm wire encoding, and partial/all-unknown exit codes"
}

fm_tool_cli_test_cases=(
test_verify_assets_checks_every_platform
test_verify_assets_stays_out_of_a_shared_tmpdir
test_verify_assets_checks_only_exact_pins_in_mixed_registry
test_platform_mapping
test_latest_reports_statuses_tsv_semver_and_npm
)
fm_test_run_cases "${fm_tool_cli_test_cases[@]}" -- "$@"
