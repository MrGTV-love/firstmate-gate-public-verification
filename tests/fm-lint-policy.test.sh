#!/usr/bin/env bash
# bin/fm-lint.sh's modes and refusals: CI and fast mode, an unresolvable pinned
# ShellCheck, the pin-literal and retired-owner checks, and the policy refusals
# around direct beads and ambient options. The resolver itself is tested in
# tests/fm-tool.test.sh.
# Changed-file selection lives in tests/fm-lint.test.sh; host slots, scheduling
# and memory-limit retry in tests/fm-lint-slots.test.sh; memory fallback and
# evidence, required bounds, the sidecar, seeded parity and CI inputs in
# tests/fm-lint-report.test.sh.
# The groups are contiguous slices of the former registration order, so these
# themes are approximate at the slice edges.
# Shared fixtures: tests/fm-lint-helpers.sh.

# shellcheck source=tests/fm-lint-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-lint-helpers.sh"

test_ci_rejects_explicit_fast_mode() {
  local tmp fakebin log fixture out rc
  tmp=$(fm_test_tmproot fm-lint-ci-reject-fast)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  rc=0
  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    "$LINT" --fast "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "CI accepted explicit fast lint mode (exit $rc)"$'\n'"$out"
  assert_contains "$out" "--fast is local-only" \
    "CI fast-mode rejection did not explain the policy"
  [ ! -s "$log" ] || fail "CI invoked ShellCheck after rejecting fast mode"
  pass "fm-lint.sh rejects explicit --fast mode in CI"
}

test_fast_mode_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): fast lint-defect regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-fast-bad)
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(GITHUB_ACTIONS='' CI='' "$LINT" --fast "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fast lint mode passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fast lint mode did not report the expected ShellCheck finding"
  pass "fm-lint.sh --fast catches an ordinary shell lint defect"
}

test_unresolvable_shellcheck_fails_closed() {
  local tmp fakebin out rc
  tmp=$(fm_test_tmproot fm-lint-noshellcheck)
  fakebin=$(fm_fakebin "$tmp")
  printf '#!/usr/bin/env bash\nexit 7\n' > "$fakebin/curl"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/sleep"
  chmod +x "$fakebin/curl" "$fakebin/sleep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/root.sh"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_TOOLS_DIR="$tmp/empty-cache" CI='' GITHUB_ACTIONS='' \
    "$LINT" "$tmp/root.sh" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "unresolvable ShellCheck expected exit 1, got $rc"$'\n'"$out"
  assert_contains "$out" "could not download shellcheck $REQUIRED" \
    "unresolvable ShellCheck did not name the pinned tool and version"
  assert_contains "$out" "bin/fm-tool.sh path shellcheck" \
    "unresolvable ShellCheck did not name the install command"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_TOOLS_DIR="$tmp/list-cache" CI=true GITHUB_ACTIONS='' \
    "$LINT" --list-files 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "--list-files needed a linter (exit $rc)"$'\n'"$out"
  assert_contains "$out" "bin/fm-lint.sh" "--list-files did not list the canonical file set"
  [ ! -e "$tmp/list-cache" ] || fail "--list-files resolved a linter"
  pass "an unresolvable ShellCheck fails closed, and --list-files needs no linter"
}

# fm_lint_pin_fixture <dir>: a minimal checkout with the registry, so the
# repo-wide pin checks run against planted lines only.
fm_lint_pin_fixture() {
  local dir=$1
  fm_lint_small_repo "$dir"
  mkdir -p "$dir/.github/workflows" "$dir/docs"
  git -C "$dir" init -q
  git -C "$dir" add -A
}

test_rejects_pin_literals_and_retired_owners() {
  local tmp repo out rc line retired
  tmp=$(fm_test_tmproot fm-lint-pin-literals)
  fm_lint_stub_shellcheck "$(fm_fakebin "$tmp")" "$tmp/log"
  repo="$tmp/repo"
  fm_lint_pin_fixture "$repo"
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the clean pin fixture failed lint (exit $rc)"$'\n'"$out"
  for line in "REQUIRED_SHELLCHECK=$REQUIRED" 'SHELLCHECK_VERSION=0.11.0' \
    "# pins actionlint $("$ROOT/bin/fm-tool.sh" version actionlint)" '# Use ShellCheck 0.12.0.' \
    'FM_HERDR_CI_VERSION="0.7.3"' "TREEHOUSE_PIN='1.9.0'" \
    '# needs treehouse v3.1.7-fm or later' '# Herdr pin 0.7.4' \
    'FM_TASKS_AXI_MIN=0.2.6' 'tasks-axi@0.2.6' \
    '@earendil-works/pi-coding-agent@1.8.0' 'tsc 7.0.2' 'TSC_VERSION=7.0.2' '@types/node@22.19.19'; do
    printf '#!/usr/bin/env bash\n%s\n' "$line" > "$repo/bin/planted.sh"
    git -C "$repo" add -A
    rc=0
    out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint passed a pinned version written in bin/: $line"
    assert_contains "$out" "bin/planted.sh" "the pin-literal finding did not name the file for: $line"
  done
  # Cross-tool comments attributing versions to another tool (and unrelated tokens
  # like api) must pass even when a pinned tool name appears earlier on the line.
  cat > "$repo/bin/planted.sh" <<'SH'
#!/usr/bin/env bash
# ELLIPSIS, not Pi's three ASCII dots (verified byte-level on omp 18.1.2,
# and -e shape as Pi, verified on omp 18.1.11. The differences are all at
# Herdr on omp 18.1.11
# api 1.2.3
SH
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected legitimate cross-tool or api comments (exit $rc)"$'\n'"$out"
  rm "$repo/bin/planted.sh"
  # Allowed non-pin lines: 4-part numbers, mixed-tool attributions in both orders,
  # filename-only matches (tool name in filename, version only in content), and
  # GitHub Actions SHA-pinned uses: lines.
  cat > "$repo/bin/herdr-helper.sh" <<'SH'
#!/usr/bin/env bash
FOO=1.2.3
# Herdr 1.2.3.4 build identifier
# Herdr on claude 2.1.236
# claude 2.1.236 on herdr
exit 0
SH
  printf 'steps:\n  - uses: actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683 # herdr 0.7.4\n' \
    > "$repo/.github/workflows/sha-uses.yml"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected a 4-part number, mixed-tool line, filename-only match, or SHA uses line (exit $rc)"$'\n'"$out"
  rm "$repo/bin/herdr-helper.sh" "$repo/.github/workflows/sha-uses.yml"
  printf 'run: ShellCheck 0.11.0 here\n' > "$repo/.github/workflows/planted.yml"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint passed a stale ShellCheck version in a workflow"
  assert_contains "$out" ".github/workflows/planted.yml" "the workflow pin-literal finding did not name the file"
  rm "$repo/.github/workflows/planted.yml"
  # Only the registry itself is exempt, not another file that shares its name.
  printf 'ShellCheck 0.11.0\n' > "$repo/.github/fm-tools.tsv"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint exempted a pinned version in a file merely named fm-tools.tsv"
  assert_contains "$out" ".github/fm-tools.tsv" "the registry-namesake finding did not name the file"
  rm "$repo/.github/fm-tools.tsv"
  retired=$(fm_tool_retired | head -n 1)
  [ -n "$retired" ] || fail "the registry lists no retired owner to plant"
  # Historical logs under docs/verification/ may mention retired installers,
  # while active docs/ and bin/ must fail.
  mkdir -p "$repo/docs/verification"
  printf 'Historical log: ran %s on 2026-08-01.\n' "$retired" > "$repo/docs/verification/history.md"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected a retired installer mention inside docs/verification/ (exit $rc)"$'\n'"$out"
  printf 'Install with %s first.\n' "$retired" > "$repo/docs/planted.md"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint passed a reference to a retired installer in active docs/"
  assert_contains "$out" "$retired was retired" \
    "the retired-owner finding did not name the retired path"
  rm "$repo/docs/planted.md" "$repo/docs/verification/history.md"
  # A sibling-relative spelling names no repository path, only the file.
  # shellcheck disable=SC2016 # The planted line is literal script text.
  printf '#!/usr/bin/env bash\n"$SELF_DIR/%s"\n' "${retired##*/}" > "$repo/bin/planted.sh"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint passed a sibling-relative call of a retired installer"
  assert_contains "$out" "bin/planted.sh" "the sibling-relative finding did not name the file"
  rm "$repo/bin/planted.sh"
  # A retired path that survives as a tracked file fails even with zero content references.
  mkdir -p "$(dirname "$repo/$retired")"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/$retired"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint passed a tracked retired file with no content references: $retired"
  assert_contains "$out" "$retired was retired" "the surviving retired file finding did not name the path"
  git -C "$repo" rm -q -f "$retired"
  printf 'SHELLCHECK_FIXTURE=0.11.0\n' > "$repo/tests/planted.sh"
  printf 'ShellCheck 0.11.0 ran on 2026-10-01.\n' > "$repo/docs/planted.md"
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected a test fixture or dated record (exit $rc)"$'\n'"$out"
  pass "lint rejects pinned versions in bin/ and workflows and retired installer references in any spelling, not fixtures or records"
}

test_pin_literal_attribution_and_all_kinds() {
  local tmp repo out rc line
  tmp=$(fm_test_tmproot fm-lint-pin-kinds)
  fm_lint_stub_shellcheck "$(fm_fakebin "$tmp")" "$tmp/log"
  repo="$tmp/repo"
  fm_lint_pin_fixture "$repo"
  # Add exact herdr + npm tools to the active fixture registry so all kinds & aliases are exercised.
  cat >> "${FM_TOOLS_FILE:-$repo/bin/fm-tools.tsv}" <<'TSV'
tool	herdr	exact	0.7.4	-	--version	-
tool	typescript	npm	7.0.2	typescript	--version	-
tool	pi-coding-agent	npm	1.8.0	@earendil-works/pi-coding-agent	--version	-
TSV
  # Unrelated version on same line, floor comments, path-only filename match,
  # 4-part numbers, non-version floats, and GitHub Action SHA-pin uses: must PASS.
  cat > "$repo/bin/shellcheck-helper.sh" <<'SH'
#!/usr/bin/env bash
printf '1.2.3\n'
# verified live through Herdr on claude 2.1.236).
# verified live through Herdr on omp 18.1.11:
# verified on omp 18.1.11
printf 'cmux 127.0.0.1\n'
# shellcheck 1.2.3.4
FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0.6
case "${1:-}" in omp|grok) printf '0.2\n' ;; esac
SH
  cat > "$repo/bin/cmux-helper.sh" <<'SH'
#!/usr/bin/env bash
printf '0.64\n'
SH
  cat > "$repo/.github/workflows/action-sha.yml" <<'YML'
name: test
on: push
jobs:
  j:
    runs-on: ubuntu-latest
    steps:
      - uses: kunchenguid/no-mistakes/.github/actions/require-no-mistakes@f6441c96c352a18b9cadcaef6b6c7017e9ac3970 # v1.80.1
YML
  git -C "$repo" add -A
  rc=0
  out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint falsely flagged unrelated/path-only/action-sha/comment cases (exit $rc)"$'\n'"$out"

  # Every kind (floor, verified, npm), alias, 2-part floor, and split floor must FAIL.
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '#!/usr/bin/env bash\n%s\n' "$line" > "$repo/bin/planted-kind.sh"
    git -C "$repo" add -A
    rc=0
    out=$(CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$repo/bin/fm-lint.sh" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint missed pin literal violation: $line"
    assert_contains "$out" "bin/planted-kind.sh" "finding did not name planted file for: $line"
  done <<'VIOLATIONS'
NO_MISTAKES_MIN=1.46.0
FM_QUOTA_AXI_MIN=0.1.51
VERIFIED_GROK_VERSION=0.2.117
echo "cmux 0.64"
echo "zellij 0.44"
FM_BACKEND_CMUX_MIN_MAJOR=0
FM_BACKEND_ZELLIJ_MIN_MINOR=44
echo "npm install -g @earendil-works/pi-coding-agent@1.8.0"
echo "npm install -g typescript@7.0.2"
echo "tsc 7.0.2"
VIOLATIONS
  pass "pin-literal lint enforces tool-attributed versions across exact, floor, verified, npm, aliases, and two-part floors without path/unrelated false positives"
}

test_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): lint-defect regression check"
    return
  fi
  # A script with a genuine ShellCheck finding must make the one owner exit
  # non-zero, proving local now runs real shellcheck instead of the old no-op
  # lint step. We deliberately do NOT assert SC2015 (PR 475's actual failure):
  # ShellCheck removed SC2015 in 0.11.0, so asserting it would make
  # this test itself version-fragile - the very trap being fixed. SC1007 is a
  # warning present at default severity (and is itself one of the recurring
  # classes that slipped through, PR 474).
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-bad)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$("$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not report the expected ShellCheck finding"
  pass "fm-lint.sh catches a real lint defect the old no-op gate passed"
}

test_rejects_direct_beads_cli_invocations() {
  local tmp fakebin log lint_copy invocation out rc
  tmp=$(fm_test_tmproot fm-lint-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  fm_lint_copy_resolver "$tmp/repo/bin"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for invocation in \
    'bd update fm-example --status in_progress' \
    'BD_ACTOR=firstmate bd update fm-example --status closed' \
    'env bd close fm-example' \
    'env -i BD_ACTOR=firstmate bd close fm-example' \
    'env -u BD_ACTOR bd close fm-example' \
    'env -- bd close fm-example' \
    '/usr/local/bin/bd close fm-example' \
    '"/usr/local/bin/bd" close fm-example' \
    "'/usr/local/bin/bd' close fm-example" \
    "b'd' close fm-example" \
    "/usr/local/bin/b'd' close fm-example" \
    "\$'bd' close fm-example" \
    '$"bd" close fm-example' \
    "\$'\\x62\\x64' close fm-example" \
    "\$'\\142\\144' close fm-example" \
    "b\$'\\x64' close fm-example"
  do
    printf '#!/usr/bin/env bash\n%s\n' "$invocation" > "$tmp/repo/bin/direct-beads.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a direct Beads CLI invocation: $invocation"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "lint did not identify the backend-boundary violation: $invocation"
  done
  pass "fm-lint.sh rejects direct Beads CLI invocations in firstmate core"
}

test_rejects_direct_beads_cli_in_explicit_core_path() {
  local tmp fakebin log lint_copy target spelling out rc
  tmp=$(fm_test_tmproot fm-lint-explicit-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  target="$tmp/repo/bin/direct-beads.sh"
  cp "$LINT" "$lint_copy"
  fm_lint_copy_resolver "$tmp/repo/bin"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$target"
  chmod +x "$lint_copy"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for spelling in bin/direct-beads.sh bin/../bin/direct-beads.sh; do
    rc=0
    out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" "$lint_copy" "$spelling" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "explicit core path bypassed backend-purity lint: $spelling"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "explicit core path did not report the backend-boundary violation: $spelling"
  done
  pass "fm-lint.sh enforces backend purity for explicit core paths"
}

# The supervision grace and the watcher beacon age have one owner,
# bin/fm-wake-lib.sh (fm_poll_derived_grace, fm_watcher_beacon_fresh and
# fm_watcher_beacon_age). A copy anywhere else in core bin/ fails lint, while
# writes of the beacon and other domains' graces stay legal.
test_rejects_supervision_grace_copies() {
  local tmp fakebin log lint_copy copy expected out rc
  tmp=$(fm_test_tmproot fm-lint-supervision-grace)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  fm_lint_copy_resolver "$tmp/repo/bin"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/tests/noop.test.sh"
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  # The owner may spell both, and the legitimate forms stay legal anywhere.
  cat > "$tmp/repo/bin/fm-wake-lib.sh" <<'SH'
#!/usr/bin/env bash
derived=300
age=$(fm_path_age "$state/.last-watcher-beat")
SH
  cat > "$tmp/repo/bin/legit.sh" <<'SH'
#!/usr/bin/env bash
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
fm_watcher_beacon_fresh "$STATE" "$GRACE" || echo stale
age=$(fm_watcher_beacon_age "$STATE")
touch "$STATE/.last-watcher-beat"
ORPHAN_GRACE=3600
local_grace=1800
  local grace=1800 memo_applies=1
grace=${FM_SUPERVISION_ENGINE_GRACE:-30}
case "$grace" in ''|0*|*[!0-9]*) grace=30 ;; esac
SH
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected the owner or a legitimate grace form"$'\n'"$out"

  while IFS= read -r copy; do
    expected=${copy##* => }
    copy=${copy% => *}
    printf '#!/usr/bin/env bash\n%s\n' "$copy" > "$tmp/repo/bin/copy.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a supervision grace copy: $copy"
    assert_contains "$out" "bin/copy.sh:2: $expected" "lint did not name the copy: $copy"
  done <<'CASES'
GRACE=${FM_GUARD_GRACE:-300} => supervision grace literal
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-240}} => supervision grace literal
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-90} => supervision grace literal
  case "$grace" in ''|0) grace=300 ;; esac => supervision grace literal
beat_age=$(fm_path_age "$STATE/.last-watcher-beat") => watcher beacon age read
  [ "$(fm_path_age "$BEAT")" -ge "$GRACE" ] || return 1 => watcher beacon age read
m=$(fm_path_mtime "$beat") => watcher beacon age read
  local grace=${2:-300} => supervision grace literal
GRACE="${1:-300}" => supervision grace literal
age=$(fm_path_age "$beacon") => watcher beacon age read
m=$(fm_path_mtime "${beacon}") => watcher beacon age read
[ "$BEACON" -nt "$marker" ] || return 1 => watcher beacon age read
age=$(fm_path_age "${BEAT_FILE}") => watcher beacon age read
CASES

  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nbeacon_path="$STATE/.last-watcher-beat"\nage=$(fm_path_age "$beacon_path")\n' \
    > "$tmp/repo/bin/copy.sh"
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint accepted a beacon-age read through a path alias"
  assert_contains "$out" "bin/copy.sh:3: watcher beacon age read" "lint did not name the aliased beacon-age read"
  pass "fm-lint.sh rejects supervision grace literals and beacon-age reads outside their owner"
}

test_ignores_ambient_shellcheck_opts() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): ambient options regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-opts)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(SHELLCHECK_OPTS='--exclude=SC1007' "$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh allowed ambient SHELLCHECK_OPTS to hide a finding"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not neutralize ambient SHELLCHECK_OPTS"
  pass "fm-lint.sh ignores ambient ShellCheck options"
}

test_clean_fixture_passes() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): clean fixture check"
    return
  fi
  local tmp good rc
  tmp=$(fm_test_tmproot fm-lint-good)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${1:-}" ] && [ -d "$1" ]; then
  printf 'ok\n'
fi
SH
  rc=0
  "$LINT" "$good" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-lint.sh flagged a clean fixture (exit $rc)"
  pass "fm-lint.sh passes a clean fixture"
}

fm_lint_test_cases=(
test_ci_rejects_explicit_fast_mode
test_fast_mode_catches_a_real_lint_defect
test_unresolvable_shellcheck_fails_closed
test_rejects_pin_literals_and_retired_owners
test_pin_literal_attribution_and_all_kinds
test_catches_a_real_lint_defect
test_rejects_direct_beads_cli_invocations
test_rejects_direct_beads_cli_in_explicit_core_path
test_rejects_supervision_grace_copies
test_ignores_ambient_shellcheck_opts
test_clean_fixture_passes
)
fm_lint_run "$@"
