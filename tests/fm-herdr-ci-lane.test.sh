#!/usr/bin/env bash
# Contract tests for Slice 3: the tests-herdr CI workflow lane, bound
# bin/fm-herdr-ci-cleanup.sh snapshot/teardown, and PATH-free / conflicting-PATH
# FM_HERDR_BIN & FM_TREEHOUSE_BIN resolution across backend, bootstrap, and
# session-cleanup helpers.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-tools-lib.sh
. "$ROOT/bin/fm-tools-lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"
CLEANUP="$ROOT/bin/fm-herdr-ci-cleanup.sh"

# --- tests-herdr CI workflow contract ----------------------------------------

test_tests_herdr_workflow_pins_isolates_and_guards_cleanup() {
  local retired_list
  retired_list=$(fm_tool_retired)
  ruby -ryaml -ropen3 -rtmpdir - "$CI_WORKFLOW" "$ROOT" "$retired_list" <<'RUBY' || fail "tests-herdr workflow contract"
doc = YAML.load_file(ARGV[0])
root = ARGV[1]
retired_paths = ARGV[2].lines.map(&:strip).reject(&:empty?)
steps = doc.fetch("jobs").fetch("tests-herdr").fetch("steps")
all_runs = steps.map { |s| s["run"].to_s }.join("\n")

retired_paths.each do |path|
  base = File.basename(path)
  raise "tests-herdr still mentions retired #{base}" if all_runs.include?(base)
end
raise "tests-herdr does not resolve herdr through bin/fm-tool.sh path herdr" \
  unless all_runs.include?("bin/fm-tool.sh path herdr")
raise "tests-herdr does not resolve treehouse through bin/fm-tool.sh path treehouse" \
  unless all_runs.include?("bin/fm-tool.sh path treehouse")
raise "tests-herdr does not isolate XDG_CONFIG_HOME under RUNNER_TEMP" \
  unless all_runs.include?("XDG_CONFIG_HOME=")
raise "tests-herdr does not assert exact Herdr pin from bin/fm-tool.sh version herdr" \
  unless all_runs.include?("bin/fm-tool.sh version herdr")

run_step = steps.find { |s| s["id"] == "run-real-herdr-family" } or raise "missing run-real-herdr-family step"
%w[herdr treehouse tasks-axi].each do |tool|
  raise "run-real-herdr-family missing --fail-on-gate-skip '#{tool} not found'" \
    unless run_step.fetch("run").include?("--fail-on-gate-skip '#{tool} not found'")
end

cleanup = steps.find { |s| s["id"] == "cleanup-herdr-lab-sessions" } or raise "missing cleanup-herdr-lab-sessions step"
raise "cleanup step must be always()" unless cleanup["if"].to_s.strip == "always()"

# Execute the real cleanup step with FM_HERDR_BIN unset and an ambient PATH
# herdr stub that fails loudly if touched: it must skip cleanly (exit 0) and
# never touch ambient PATH.
Dir.mktmpdir("fm-ci-cleanup-noop-") do |tmp|
  fakebin = File.join(tmp, "fakebin")
  Dir.mkdir(fakebin)
  ambient_log = File.join(tmp, "ambient-called")
  File.write(File.join(fakebin, "herdr"), "#!/usr/bin/env bash\ntouch '#{ambient_log}'\nexit 99\n")
  File.chmod(0o755, File.join(fakebin, "herdr"))
  env = {
    "PATH" => "#{fakebin}:#{ENV['PATH']}",
    "RUNNER_TEMP" => tmp,
    "CI" => "true",
    "FM_HERDR_BIN" => "",
  }
  out, status = Open3.capture2e(env, "bash", "-eu", "-c", cleanup.fetch("run"), chdir: root)
  raise "cleanup step failed with unset FM_HERDR_BIN:\n#{out}" unless status.success?
  raise "cleanup step fell back to ambient PATH herdr!" if File.exist?(ambient_log)
end
RUBY
  pass "tests-herdr resolves pins via fm-tool.sh, isolates XDG_CONFIG_HOME, fails on treehouse skip, and skips cleanup without ambient PATH fallback"
}

# --- fm-herdr-ci-cleanup.sh bound snapshot & refusal contract ----------------

make_fake_herdr_for_cleanup() {  # <bin-path> <state-dir> <namespace>
  local bin=$1 state=$2 ns=$3
  cat > "$bin" <<SH
#!/usr/bin/env bash
set -eu
state='$state'
ns='$ns'
printf '%s\\n' "\$*" >> "\$state/calls.log"
case "\${1:-} \${2:-}" in
  'session list')
    cat "\$state/sessions.json"
    ;;
  'session stop')
    printf 'stop:%s\\n' "\$3" >> "\$state/mutations.log"
    printf '{"ok":true}\\n'
    ;;
  'session delete')
    printf 'delete:%s\\n' "\$3" >> "\$state/mutations.log"
    jq -c --arg n "\$3" '.sessions |= map(select(.name != \$n))' "\$state/sessions.json" > "\$state/sessions.json.tmp"
    mv "\$state/sessions.json.tmp" "\$state/sessions.json"
    printf '{"ok":true}\\n'
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$bin"
}

test_ci_cleanup_binds_snapshot_refuses_mismatches_and_cleans_owned_only() {
  local tmp sdir bin1 bin2 amb snap out rc
  tmp=$(fm_test_tmproot fm-ci-cleanup)
  sdir="$tmp/state"
  mkdir -p "$sdir" "$tmp/bin1" "$tmp/bin2" "$tmp/amb"
  bin1="$tmp/bin1/herdr"
  bin2="$tmp/bin2/herdr"
  amb="$tmp/amb/herdr"
  snap="$tmp/snapshot.json"
  make_fake_herdr_for_cleanup "$bin1" "$sdir" "$tmp/ns-a/herdr"
  make_fake_herdr_for_cleanup "$bin2" "$sdir" "$tmp/ns-a/herdr"
  printf '#!/usr/bin/env bash\ntouch %q\nexit 99\n' "$tmp/amb-called" > "$amb"
  chmod +x "$amb"

  # Initial state: default + one pre-existing lab session.
  cat > "$sdir/sessions.json" <<JSON
{"sessions":[
  {"default":true,"name":"default","running":true,"session_dir":"$tmp/ns-a/herdr"},
  {"default":false,"name":"fm-lab-preexisting","running":true,"session_dir":"$tmp/ns-a/herdr/sessions/fm-lab-preexisting"}
]}
JSON

  # In CI without FM_HERDR_BIN: refuses ambient PATH fallback.
  rc=0
  out=$(CI=true env -u FM_HERDR_BIN PATH="$tmp/amb:$PATH" "$CLEANUP" snapshot "$snap" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "CI snapshot without FM_HERDR_BIN succeeded: $out"
  assert_contains "$out" "refusing ambient PATH fallback" "missing CI ambient fallback refusal"
  [ ! -e "$tmp/amb-called" ] || fail "CI cleanup executed ambient PATH herdr"

  # Snapshot binds herdr_bin + namespace (version 2).
  FM_HERDR_BIN="$bin1" CI=true "$CLEANUP" snapshot "$snap" 2>/dev/null || fail "snapshot failed"
  jq -e --arg ns "$tmp/ns-a/herdr" '.version == 2 and .namespace == $ns and (.sessions | length) == 2' "$snap" >/dev/null \
    || fail "snapshot was not bound to version 2 + namespace: $(cat "$snap")"

  # Add a job-owned lab session, a foreign-namespace lab session, and a non-lab session.
  cat > "$sdir/sessions.json" <<JSON
{"sessions":[
  {"default":true,"name":"default","running":true,"session_dir":"$tmp/ns-a/herdr"},
  {"default":false,"name":"fm-lab-preexisting","running":true,"session_dir":"$tmp/ns-a/herdr/sessions/fm-lab-preexisting"},
  {"default":false,"name":"fm-lab-owned-1","running":true,"session_dir":"$tmp/ns-a/herdr/sessions/fm-lab-owned-1"},
  {"default":false,"name":"fm-lab-foreign","running":true,"session_dir":"$tmp/ns-other/herdr/sessions/fm-lab-foreign"},
  {"default":false,"name":"personal-work","running":true,"session_dir":"$tmp/ns-a/herdr/sessions/personal-work"}
]}
JSON

  # Mismatched herdr_bin refuses without mutating anything.
  rc=0
  out=$(FM_HERDR_BIN="$bin2" CI=true "$CLEANUP" teardown "$snap" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown accepted mismatched herdr_bin: $out"
  assert_contains "$out" "does not match active" "mismatched herdr_bin refusal not named"
  [ ! -e "$sdir/mutations.log" ] || fail "mismatched herdr_bin mutated sessions"

  # Unbound / v1 array snapshot refuses without mutating anything.
  printf '["default"]\n' > "$tmp/legacy-snap.json"
  rc=0
  out=$(FM_HERDR_BIN="$bin1" CI=true "$CLEANUP" teardown "$tmp/legacy-snap.json" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown accepted legacy unbound snapshot: $out"
  assert_contains "$out" "invalid or unbound snapshot" "invalid snapshot refusal not named"
  [ ! -e "$sdir/mutations.log" ] || fail "invalid snapshot mutated sessions"

  # Mismatched namespace refuses without mutating anything.
  jq -c '.namespace = "/elsewhere/herdr"' "$snap" > "$tmp/wrong-ns.json"
  rc=0
  out=$(FM_HERDR_BIN="$bin1" CI=true "$CLEANUP" teardown "$tmp/wrong-ns.json" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown accepted mismatched namespace: $out"
  assert_contains "$out" "snapshot namespace" "mismatched namespace refusal not named"
  [ ! -e "$sdir/mutations.log" ] || fail "mismatched namespace mutated sessions"

  # Matching herdr_bin + namespace tears down ONLY fm-lab-owned-1.
  FM_HERDR_BIN="$bin1" CI=true "$CLEANUP" teardown "$snap" 2>/dev/null || fail "valid teardown failed"
  assert_equals "$(printf 'stop:fm-lab-owned-1\ndelete:fm-lab-owned-1')" "$(cat "$sdir/mutations.log")" \
    "teardown touched sessions outside the job-owned lab set"
  pass "fm-herdr-ci-cleanup.sh binds snapshots to herdr_bin and namespace, refuses mismatches and CI PATH fallback, and cleans only owned lab sessions"
}

# --- PATH-absent and conflicting-PATH resolution for availability & cleanup ---

test_availability_and_cleanup_honor_pinned_bins_without_path_and_over_conflicting_path() {
  local tmp good bad clean_path home out rc
  tmp=$(fm_test_tmproot fm-pinned-bins)
  good="$tmp/good"
  bad="$tmp/bad"
  home="$tmp/home"
  mkdir -p "$good" "$bad" "$home/state" "$home/config"

  cat > "$good/herdr" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> '$tmp/good-herdr.log'
case "\${1:-} \${2:-}" in
  'workspace list') printf '{"result":{"workspaces":[]}}\\n' ;;
  *) printf '{"ok":true}\\n' ;;
esac
SH
  cat > "$good/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "get --help" ]; then
  printf 'Usage: treehouse get [--lease]\n'
  exit 0
fi
exit 0
SH
  printf '#!/usr/bin/env bash\ntouch %q\nexit 1\n' "$tmp/bad-herdr-ran" > "$bad/herdr"
  cat > "$bad/treehouse" <<SH
#!/usr/bin/env bash
touch '$tmp/bad-treehouse-ran'
printf 'Usage: treehouse get (no lease support)\n'
exit 0
SH
  chmod +x "$good/herdr" "$good/treehouse" "$bad/herdr" "$bad/treehouse"

  # Build a minimal PATH directory containing standard utilities (no herdr, no treehouse).
  clean_path="$tmp/clean-path"
  mkdir -p "$clean_path"
  for tool in bash env dirname basename jq grep sed awk tr mkdir rm cp mv cat head tail sort wc cut uname ps python3; do
    p=$(command -v "$tool" 2>/dev/null || true)
    [ -n "$p" ] && ln -sf "$p" "$clean_path/$tool"
  done

  # 1. Both herdr and treehouse ABSENT from PATH, provided only via FM_HERDR_BIN / FM_TREEHOUSE_BIN.
  PATH="$clean_path" FM_HERDR_BIN="$good/herdr" FM_TREEHOUSE_BIN="$good/treehouse" bash -c '
    . "$1/bin/fm-backend.sh"
    fm_backend_required_tool_available herdr herdr || exit 11
    fm_backend_required_tool_available herdr treehouse || exit 12
    fm_backend_required_tool_available tmux treehouse || exit 13
  ' _ "$ROOT" || fail "fm_backend_required_tool_available failed when tools were absent from PATH"

  # 2. Non-executable FM_HERDR_BIN / FM_TREEHOUSE_BIN must fail even when conflicting stubs exist on PATH.
  rc=0
  PATH="$bad:$clean_path" FM_HERDR_BIN="$tmp/missing-herdr" bash -c '
    . "$1/bin/fm-backend.sh"
    fm_backend_required_tool_available herdr herdr
  ' _ "$ROOT" || rc=$?
  [ "$rc" -ne 0 ] || fail "fm_backend_required_tool_available fell through to PATH when FM_HERDR_BIN was missing"
  rc=0
  PATH="$bad:$clean_path" FM_TREEHOUSE_BIN="$tmp/missing-treehouse" bash -c '
    . "$1/bin/fm-backend.sh"
    fm_backend_required_tool_available herdr treehouse
  ' _ "$ROOT" || rc=$?
  [ "$rc" -ne 0 ] || fail "fm_backend_required_tool_available fell through to PATH when FM_TREEHOUSE_BIN was missing"

  # 3. Bootstrap treehouse_supports_lease uses FM_TREEHOUSE_BIN over conflicting wrong-version PATH stub.
  PATH="$bad:$clean_path" FM_TREEHOUSE_BIN="$good/treehouse" bash -c '
    bin=${FM_TREEHOUSE_BIN:-treehouse}
    grep -Eq "(^|[^[:alnum:]_-])--lease([^[:alnum:]_-]|$)" < <("$bin" get --help 2>&1)
  ' || fail "treehouse_supports_lease check failed with FM_TREEHOUSE_BIN"
  [ ! -e "$tmp/bad-treehouse-ran" ] || fail "conflicting PATH treehouse ran despite FM_TREEHOUSE_BIN"

  # 4. fm-herdr-session-cleanup.sh uses FM_HERDR_BIN with herdr absent from PATH and over conflicting PATH stub.
  printf 'version=1\ntask_id=t1\nprojection_id=AbCdEfGhIjKlMnOpQrStUv\n' > "$home/state/t1.herdr-presentation"
  out=$(PATH="$bad:$clean_path" FM_HOME="$home" FM_HERDR_BIN="$good/herdr" HERDR_SESSION=fm-lab-test \
    "$ROOT/bin/fm-herdr-session-cleanup.sh" 2>&1) || fail "session cleanup failed: $out"
  [ -s "$tmp/good-herdr.log" ] || fail "session cleanup did not invoke FM_HERDR_BIN"
  [ ! -e "$tmp/bad-herdr-ran" ] || fail "session cleanup invoked conflicting PATH herdr"

  # 5. Also verify with herdr completely absent from PATH (clean_path only).
  : > "$tmp/good-herdr.log"
  out=$(PATH="$clean_path" FM_HOME="$home" FM_HERDR_BIN="$good/herdr" HERDR_SESSION=fm-lab-test \
    "$ROOT/bin/fm-herdr-session-cleanup.sh" 2>&1) || fail "PATH-absent session cleanup failed: $out"
  [ -s "$tmp/good-herdr.log" ] || fail "PATH-absent session cleanup did not invoke FM_HERDR_BIN"

  pass "availability checks, bootstrap lease probe, and session cleanup honor FM_HERDR_BIN and FM_TREEHOUSE_BIN with PATH absent or conflicting"
}

fm_herdr_ci_lane_cases=(
test_tests_herdr_workflow_pins_isolates_and_guards_cleanup
test_ci_cleanup_binds_snapshot_refuses_mismatches_and_cleans_owned_only
test_availability_and_cleanup_honor_pinned_bins_without_path_and_over_conflicting_path
)
fm_test_run_cases "${fm_herdr_ci_lane_cases[@]}" -- "$@"
