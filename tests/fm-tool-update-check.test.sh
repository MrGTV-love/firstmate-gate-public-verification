#!/usr/bin/env bash
# Tests for fm-tool-update-check.sh, the watched tooling update report.
#
# The case that matters most is PATH skew: a tool that has already installed its
# newer copy, while PATH still resolves an older one. On 2026-08-20 that exact
# shape broke this fleet. Herdr self-installed 0.8.2 into ~/.local/bin, a version
# manager kept its own 0.8.0 earlier on PATH inside a directory named "latest",
# and every Herdr command then failed on a protocol mismatch. A check that only
# asks "is a newer version published" reports everything up to date and misses
# it, so test_path_skew_is_reported_from_every_copy reproduces the incident and
# asserts the report names the older copy PATH resolves AND the newer copy that
# is already installed. A single `command -v` lookup cannot know the second
# version, so that assertion fails against any build without real per-copy
# probing.
#
# The fixtures use a synthetic command name and their own temporary PATH
# directories, so no case ever probes, launches, or otherwise touches a tool
# actually installed on this host.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-tool-update-check.sh"
CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-tool-update-check)

# Exported here, at the top level, because git_fixture runs inside a command
# substitution and an export from that subshell never reaches the cases, which
# make fixture commits of their own. A host with no git identity configured
# would otherwise fail those commits and leave the fixture in a shape the case
# did not ask for.
fm_git_identity fmtest fmtest@example.invalid

# The incident's tool, under a name that cannot exist on this host.
TOOL=herdr-fixture

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/config"
  printf '%s\n' "$home"
}

# make_copy <dir> <command> <version-output>: an executable copy that answers
# --version with the given text and nothing else.
make_copy() {
  local dir=$1 command_name=$2 text=$3
  mkdir -p "$dir"
  cat > "$dir/$command_name" <<SH
#!/usr/bin/env bash
printf '%s\n' '$text'
SH
  chmod 0755 "$dir/$command_name"
}

# make_slow_copy <dir> <command> <seconds>: a copy that answers far too late, so a
# case can exercise a silent, CPU-idle probe.
make_slow_copy() {
  local dir=$1 command_name=$2 seconds=$3
  mkdir -p "$dir"
  cat > "$dir/$command_name" <<SH
#!/usr/bin/env bash
sleep $seconds
printf 'herdr 0.8.2\n'
SH
  chmod 0755 "$dir/$command_name"
}

# make_counting_copy <dir> <command> <version-output> <log>: the same copy, which
# also appends one line to <log> every time it runs, so a case can assert how
# many times the check actually probed it.
make_counting_copy() {
  local dir=$1 command_name=$2 text=$3 log=$4
  mkdir -p "$dir"
  cat > "$dir/$command_name" <<SH
#!/usr/bin/env bash
printf 'probed\n' >> '$log'
printf '%s\n' '$text'
SH
  chmod 0755 "$dir/$command_name"
}

write_config() {
  local home=$1
  shift
  printf '%s\n' "$*" > "$home/config/watched-tools.json"
}

# The fixture directories first, then the ambient PATH, which the check needs
# because it shells out to ordinary tools such as jq, git, date, grep, stat, and
# timeout. What keeps a tool installed on this host out of a fixture is the
# synthetic command name, not this PATH, so every case watches a command name
# that cannot exist here.
fixture_path() {
  printf '%s:%s\n' "$1" "$PATH"
}

# Use an isolated home and disable the reporting cadence gate for each case.
run_check() {
  local home=$1 path=$2 out=$3
  shift 3
  local status=0
  env FM_CHECK_TIMEOUT=30 "$@" FM_HOME="$home" PATH="$path" FM_TOOL_UPDATE_INTERVAL=0 "$CHECK" >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "check exit"
}

# --- the regression this script exists for ----------------------------------

test_path_skew_is_reported_from_every_copy() {
  local home stale fresh out report
  home=$(make_home skew)
  # The stale copy sits in a directory named "latest" on purpose: the incident's
  # version manager did exactly that, so a directory name is no evidence at all.
  stale="$TMP_ROOT/skew/mise/installs/herdr/latest/bin"
  fresh="$TMP_ROOT/skew/local/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\",\"version_args\":[\"--version\"]}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$stale:$fresh")" "$out"
  report=$(cat "$out")

  assert_contains "$report" "herdr update not in effect" "PATH skew was not reported as an update that is not in effect"
  # Both sides of the comparison must be named, and the newer one can only be
  # known by asking a copy other than the one PATH resolves.
  assert_contains "$report" "PATH resolves 0.8.0 at $stale/$TOOL" "the report does not name the older version PATH actually resolves"
  assert_contains "$report" "0.8.2 is installed at $fresh/$TOOL" "the report does not name the newer installed copy, so no other PATH copy was asked for its version"
  assert_not_contains "$report" "update available" "PATH skew must not be reported as a published update"
  assert_contains "$report" "$(printf 'tool updates:')" "the report is missing its one-line prefix"
  [ "$(wc -l < "$out" | tr -d '[:space:]')" = 1 ] || fail "the report must be exactly one line for the wake record"
  pass "PATH skew is reported by asking every copy on PATH for its own version"
}

test_newest_copy_first_on_path_is_silent() {
  local home stale fresh out
  # Control for the case above: the same two copies, the newer one resolved
  # first, must produce no report at all.
  home=$(make_home no-skew)
  stale="$TMP_ROOT/no-skew/mise/installs/herdr/latest/bin"
  fresh="$TMP_ROOT/no-skew/local/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$fresh:$stale")" "$out"
  [ ! -s "$out" ] || fail "check reported skew when PATH already resolves the newest copy: $(cat "$out")"
  pass "no report when PATH already resolves the newest installed copy"
}

test_identical_versions_are_silent() {
  local home first second out
  home=$(make_home same-version)
  first="$TMP_ROOT/same-version/a/bin"
  second="$TMP_ROOT/same-version/b/bin"
  make_copy "$first" "$TOOL" 'herdr 0.8.2'
  make_copy "$second" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$first:$second")" "$out"
  [ ! -s "$out" ] || fail "two copies of the same version reported skew: $(cat "$out")"
  pass "two copies of the same version are not skew"
}

test_one_copy_reached_twice_is_probed_once() {
  local home dir link out log probes
  # A single install reachable through two PATH entries must not read as two
  # installs, or a symlinked bin directory would report skew against itself.
  # Silence alone does not prove that, because two answers of the same version
  # are silent too, so count the probes: the one install must be asked once.
  home=$(make_home one-copy)
  dir="$TMP_ROOT/one-copy/real/bin"
  link="$TMP_ROOT/one-copy/linked-bin"
  log="$TMP_ROOT/one-copy/probes.log"
  make_counting_copy "$dir" "$TOOL" 'herdr 0.8.2' "$log"
  ln -s "$dir" "$link"
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  : > "$log"
  run_check "$home" "$(fixture_path "$dir:$link")" "$out"
  [ ! -s "$out" ] || fail "one copy reached through two PATH entries reported a finding: $(cat "$out")"
  probes=$(wc -l < "$log" | tr -d ' ')
  [ "$probes" = 1 ] || fail "one install reached through two PATH entries was probed $probes times, so the two entries were not recognized as one install"
  pass "one copy reached through two PATH entries is probed once as one install"
}

test_unreadable_version_is_a_failure_not_a_pass() {
  local home dir out report
  # A copy that will not say what it is cannot be called current.
  home=$(make_home mute)
  dir="$TMP_ROOT/mute/bin"
  make_copy "$dir" "$TOOL" 'no version here'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "herdr check failed" "a copy that reports no version was treated as current"
  assert_contains "$report" "$dir/$TOOL did not report a version" "the failing copy was not named"
  pass "a copy that reports no version is a check failure, not a pass"
}

test_missing_command_is_reported() {
  local home out
  home=$(make_home absent)
  write_config "$home" '{"tools":[{"name":"herdr","command":"herdr-absent-fixture"}]}'
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "herdr check failed: herdr-absent-fixture is not on PATH" "a watched command missing from PATH was not reported"
  pass "a watched command missing from PATH is reported"
}

# --- published updates ------------------------------------------------------

test_announced_update_is_reported_from_the_tool_itself() {
  local home dir out report
  # no-mistakes already announces its own update on stderr; read that rather
  # than reimplementing its version lookup.
  home=$(make_home announce)
  dir="$TMP_ROOT/announce/bin"
  mkdir -p "$dir"
  cat > "$dir/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
printf '1.46.0\n'
printf 'A new version of no-mistakes is available: v1.46.0 -> v1.47.0\n' >&2
SH
  chmod 0755 "$dir/no-mistakes-fixture"
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "no-mistakes update available: A new version of no-mistakes is available: v1.46.0 -> v1.47.0" "the tool's own update announcement was not reported"
  assert_not_contains "$report" "not in effect" "a published update must not be reported as PATH skew"
  pass "a tool's own update announcement is read from its output"
}

test_announced_update_already_installed_is_not_double_reported() {
  local home first second out report
  # One completed install: the newer copy sits on PATH behind the older
  # self-installing copy, so PATH skew is already reported. The older copy
  # keeps announcing the very release it has already been superseded by, and
  # that announcement must not also be read as a still-available update.
  home=$(make_home announce-installed)
  first="$TMP_ROOT/announce-installed/old/bin"
  second="$TMP_ROOT/announce-installed/new/bin"
  mkdir -p "$first" "$second"
  cat > "$first/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
printf '1.46.0\n'
printf 'A new version of no-mistakes is available: v1.46.0 -> v1.47.0\n' >&2
SH
  chmod 0755 "$first/no-mistakes-fixture"
  make_copy "$second" "no-mistakes-fixture" '1.47.0'
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$first:$second")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "no-mistakes update not in effect" "the already-installed newer copy was not reported as PATH skew"
  assert_not_contains "$report" "update available" "an announcement naming an already-installed version was also reported as a still-available update"
  pass "an announcement naming an already-installed version is not also reported as an available update"
}

test_announced_update_newer_than_installed_is_still_reported() {
  local home first second out report
  # Control: the announced version is genuinely newer than every installed
  # copy, so it must still be reported as available alongside the skew.
  home=$(make_home announce-not-installed)
  first="$TMP_ROOT/announce-not-installed/old/bin"
  second="$TMP_ROOT/announce-not-installed/new/bin"
  mkdir -p "$first" "$second"
  cat > "$first/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
printf '1.46.0\n'
printf 'A new version of no-mistakes is available: v1.46.0 -> v1.47.0\n' >&2
SH
  chmod 0755 "$first/no-mistakes-fixture"
  make_copy "$second" "no-mistakes-fixture" '1.46.5'
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$first:$second")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "no-mistakes update available: A new version of no-mistakes is available: v1.46.0 -> v1.47.0" "an announcement naming a version newer than every installed copy was not reported"
  assert_contains "$report" "no-mistakes update not in effect" "the installed newer-than-resolved copy was not reported as PATH skew"
  pass "an announcement naming a version newer than every installed copy is still reported as available"
}

test_announcement_is_read_from_a_second_command() {
  local home dir out report quiet_home
  # The real no-mistakes prints its version for --version but announces a new
  # release only on its other commands, so the announcement has to be asked of a
  # command of its own while the version probe keeps reporting the version.
  home=$(make_home announce-args)
  dir="$TMP_ROOT/announce-args/bin"
  mkdir -p "$dir"
  cat > "$dir/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'no-mistakes version v1.46.0\n'
  exit 0
fi
printf 'A new version of no-mistakes is available: v1.46.0 -> v1.53.0\n' >&2
printf 'Usage: no-mistakes <command>\n'
SH
  chmod 0755 "$dir/no-mistakes-fixture"
  out="$home/out.txt"

  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","version_args":["--version"],"announce_args":["--help"],"announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  run_check "$home" "$(fixture_path "$dir")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "no-mistakes update available: A new version of no-mistakes is available: v1.46.0 -> v1.53.0" "the announcement was not read from the command that carries it"
  assert_not_contains "$report" "check failed" "the version probe stopped reporting this copy's version"

  # Control: the same tool watched without announce_args sees only the version
  # probe, which never carries the announcement, so the update is missed.
  quiet_home=$(make_home announce-args-control)
  write_config "$quiet_home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","version_args":["--version"],"announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  run_check "$quiet_home" "$(fixture_path "$dir")" "$quiet_home/out.txt"
  [ ! -s "$quiet_home/out.txt" ] || fail "the control home reported without a second command, so this test proves nothing: $(cat "$quiet_home/out.txt")"
  pass "an announcement carried by another command is read from that command"
}

test_unusable_announce_pattern_is_reported_not_read_as_silence() {
  local home dir out status
  # A pattern the search cannot use answers exactly like a tool with nothing to
  # announce, which is the silently dead update source this check exists to
  # prevent. It is reported as that tool's own check failure.
  home=$(make_home bad-pattern)
  dir="$TMP_ROOT/bad-pattern/bin"
  make_copy "$dir" no-mistakes-fixture 'no-mistakes version v1.46.0'
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","announce_pattern":"A new version of no-mistakes is available: ([^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out"
  assert_contains "$(cat "$out")" "no-mistakes check failed: announce_pattern is not a usable extended regular expression" "a pattern that cannot be used was read as nothing to announce"

  # Arming is a deliberate operator action, so the same registry refuses it
  # rather than arming a check with a source that can never fire.
  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm with an unusable announce_pattern exit"
  assert_absent "$home/state/tool-updates.check.sh" "arm registered a check whose announcement source cannot fire"
  pass "an announce_pattern that cannot be used is reported instead of read as silence"
}

test_one_broken_pattern_does_not_blind_the_rest_of_the_sweep() {
  local home stale fresh dir out report
  # A one character typo in one tool's pattern must not turn off the detector for
  # every other tool. The PATH skew below is the whole reason this check exists,
  # so it has to be reported in the same sweep as the pattern problem.
  home=$(make_home pattern-blind)
  stale="$TMP_ROOT/pattern-blind/mise/installs/herdr/latest/bin"
  fresh="$TMP_ROOT/pattern-blind/local/bin"
  dir="$TMP_ROOT/pattern-blind/announce/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  make_copy "$dir" no-mistakes-fixture 'no-mistakes version v1.46.0'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"},{\"name\":\"no-mistakes\",\"command\":\"no-mistakes-fixture\",\"announce_pattern\":\"A new version of no-mistakes is available: ([^ ]+ -> [^ ]+\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$stale:$fresh:$dir")" "$out"
  report=$(cat "$out")
  assert_contains "$report" "herdr update not in effect: PATH resolves 0.8.0 at $stale/$TOOL" "a broken pattern on another tool suppressed the PATH skew report"
  assert_contains "$report" "no-mistakes check failed: announce_pattern is not a usable extended regular expression" "the tool whose pattern cannot be used was not named"
  [ "$(wc -l < "$out" | tr -d '[:space:]')" = 1 ] || fail "the report must stay exactly one line"
  pass "a broken pattern is reported for its own tool and the rest of the sweep still reports"
}

test_progressing_version_probe_reaches_announcement() {
  local home dir out report factor
  for factor in 1 5; do
    home=$(make_home "announce-progress-$factor")
    dir="$home/bin"
    mkdir -p "$dir"
    cat > "$dir/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  for ((step=0; step<10; step++)); do printf 'progress\n' >&2; sleep "$FM_TEST_DELAY"; done  # fixed-wait: pacing - the fake probe paces ten progress writes; nothing here decides pass/fail
  printf 'no-mistakes version v1.46.0\n'
else
  printf 'A new version of no-mistakes is available: v1.46.0 -> v1.53.0\n' >&2
fi
SH
    chmod 0755 "$dir/no-mistakes-fixture"
    write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","version_args":["--version"],"announce_args":["--help"],"announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
    out="$home/out.txt"
    run_check "$home" "$(fixture_path "$dir")" "$out" FM_TOOL_UPDATE_PROBE_SECS=2 FM_TEST_DELAY="0.$factor"
    report=$(cat "$out")
    assert_contains "$report" 'no-mistakes update available' "${factor}x version probe prevented the announcement read"
    assert_not_contains "$report" 'check unknown' 'progress was treated as a stall'
  done
  pass 'a progressing version probe at 1x and 5x still reaches its separate announcement source'
}

test_an_announcement_probe_that_does_not_answer_is_reported() {
  local home dir out report
  # no-mistakes learns about a new release from the network, so the command that
  # carries the announcement is exactly the one that stalls on a flaky link. A
  # source that was asked and never answered must not read as a clean sweep.
  home=$(make_home announce-mute)
  dir="$TMP_ROOT/announce-mute/bin"
  mkdir -p "$dir"
  cat > "$dir/no-mistakes-fixture" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'no-mistakes version v1.46.0\n'
  exit 0
fi
sleep 30
SH
  chmod 0755 "$dir/no-mistakes-fixture"
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","version_args":["--version"],"announce_args":["--help"],"announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out" FM_TOOL_UPDATE_PROBE_SECS=1
  report=$(cat "$out")
  assert_contains "$report" "no-mistakes check unknown: $dir/no-mistakes-fixture did not answer when asked for its update announcement" "an announcement probe that never answered was read as a clean sweep"
  pass "an announcement probe that does not answer is reported, not read as current"
}

test_quiet_tool_with_announce_pattern_is_silent() {
  local home dir out
  home=$(make_home announce-quiet)
  dir="$TMP_ROOT/announce-quiet/bin"
  make_copy "$dir" no-mistakes-fixture '1.46.0'
  write_config "$home" '{"tools":[{"name":"no-mistakes","command":"no-mistakes-fixture","announce_pattern":"A new version of no-mistakes is available: [^ ]+ -> [^ ]+"}]}'
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out"
  [ ! -s "$out" ] || fail "a tool announcing nothing produced a report: $(cat "$out")"
  pass "a tool that announces nothing stays silent"
}

# --- git sources ------------------------------------------------------------

# git_fixture <name>: a work repo whose origin branch is two commits ahead,
# with those commits already present locally so the count is exact.
git_fixture() {
  local name=$1 bare work
  bare="$TMP_ROOT/$name.git"
  work="$TMP_ROOT/$name"
  git init -q --bare --initial-branch=main "$bare"
  git clone -q "$bare" "$work" 2>/dev/null
  printf 'one\n' > "$work/f1"
  git -C "$work" add f1
  git -C "$work" commit -qm one
  printf 'two\n' > "$work/f2"
  git -C "$work" add f2
  git -C "$work" commit -qm two
  printf 'three\n' > "$work/f3"
  git -C "$work" add f3
  git -C "$work" commit -qm three
  git -C "$work" push -q origin main
  git -C "$work" remote set-head origin main >/dev/null 2>&1
  printf '%s\n' "$work"
}

test_commits_behind_origin_are_reported() {
  local home work out head_before
  home=$(make_home git-behind)
  work=$(git_fixture git-behind-repo)
  git -C "$work" reset -q --hard HEAD~2
  head_before=$(git -C "$work" rev-parse HEAD)
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "firstmate update available: local main is 2 commits behind origin/main" "commits behind the origin branch were not reported"
  # The probe is read-only: the watched repository must be untouched.
  [ "$(git -C "$work" rev-parse HEAD)" = "$head_before" ] || fail "the check moved the watched repository's HEAD"
  git -C "$work" diff --quiet || fail "the check left changes in the watched repository"
  pass "commits behind the origin branch are reported without touching the repository"
}

test_default_branch_is_detected_when_branch_is_omitted() {
  local home work out
  home=$(make_home git-default)
  work=$(git_fixture git-default-repo)
  git -C "$work" reset -q --hard HEAD~1
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "firstmate update available: local main is 1 commit behind origin/main" "the default branch was not detected from the remote"
  pass "an omitted branch is detected from the remote's default branch"
}

test_default_branch_is_asked_of_the_remote_when_the_clone_has_no_record() {
  local home work out
  # A --single-branch clone, or one that never ran remote set-head, has no local
  # refs/remotes/origin/HEAD. The remote still knows its default branch, so this
  # must report the update rather than an unactionable check failure.
  home=$(make_home git-symref)
  work=$(git_fixture git-symref-repo)
  git -C "$work" remote set-head origin --delete >/dev/null 2>&1
  git -C "$work" reset -q --hard HEAD~2
  # Ask git what it knows rather than looking for a loose ref file, which never
  # exists under a non-loose ref backend and would make this vacuous there.
  ! git -C "$work" symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1 \
    || fail "the fixture still records the remote's default branch locally"
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "firstmate update available: local main is 2 commits behind origin/main" "the default branch was not asked of the remote"
  pass "the default branch is asked of the remote when the clone has no local record"
}

test_current_and_ahead_repositories_are_silent() {
  local home work out
  home=$(make_home git-current)
  work=$(git_fixture git-current-repo)
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  [ ! -s "$out" ] || fail "an up to date repository produced a report: $(cat "$out")"

  printf 'local only\n' > "$work/f4"
  git -C "$work" add f4
  git -C "$work" commit -qm four
  rm -f "$home/state/.tool-updates"
  run_check "$home" "$PATH" "$out"
  [ ! -s "$out" ] || fail "a repository ahead of its origin branch produced a report: $(cat "$out")"
  pass "a repository that is current or ahead of its origin branch is silent"
}

test_unusable_git_source_is_reported() {
  local home out
  home=$(make_home git-broken)
  mkdir -p "$TMP_ROOT/git-broken/not-a-repo"
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$TMP_ROOT/git-broken/not-a-repo\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "firstmate check failed" "an unusable git source was not reported"
  pass "an unusable git source is reported as a check failure"
}

test_unreadable_remote_is_not_reported_as_a_missing_branch() {
  local home work out report
  # A remote that cannot be reached at all and a branch that was deleted are
  # different problems with different repairs. Reporting the first as the second
  # wakes firstmate with a diagnosis that is simply wrong, so the report must
  # name only what the probe established.
  home=$(make_home git-unreadable)
  work=$(git_fixture git-unreadable-repo)
  rm -rf "$TMP_ROOT/git-unreadable-repo.git"
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  report=$(cat "$out")
  assert_contains "$report" "firstmate check failed" "a remote that could not be read was not reported"
  assert_contains "$report" "origin could not be reached or read" "the report does not name the condition the probe actually found"
  assert_not_contains "$report" "has no branch" "a remote that could not be read was reported as a deleted branch"
  pass "a remote that cannot be read is reported as unreadable, not as a missing branch"
}

test_missing_branch_on_a_readable_remote_is_still_reported() {
  local home work out
  # The other side of the case above: the remote answers, and it really does not
  # have the watched branch, so that must still be reported as a missing branch.
  home=$(make_home git-no-branch)
  work=$(git_fixture git-no-branch-repo)
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"release\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "firstmate check failed: origin has no branch release" "a branch the remote does not have was not reported as missing"
  pass "a branch a readable remote does not have is still reported as missing"
}

test_git_probes_continue_after_an_unknown_command() {
  local home work slow out report
  home=$(make_home git-after-unknown)
  work=$(git_fixture git-after-unknown-repo)
  git -C "$work" reset -q --hard HEAD~2
  slow="$home/bin"
  make_slow_copy "$slow" "$TOOL" 30
  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"command\":\"$TOOL\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$slow")" "$out" FM_TOOL_UPDATE_PROBE_SECS=1
  report=$(cat "$out")
  assert_contains "$report" 'check unknown' 'silent version probe was not detected'
  assert_contains "$report" '2 commits behind' 'a stopped version probe prevented independent git evidence'
  assert_grep 'fm-tool-updates-v1' "$home/state/.tool-updates" 'an unknown sweep did not stamp its attempt'
  pass 'independent git reads still run after a silent command probe is stopped'
}

test_a_git_probe_that_does_not_answer_is_not_an_update() {
  local home work dir out report head_before
  # The local git probes are bounded too, so a bound that is hit must not be read
  # as the answer "this clone does not have that commit". This clone is ahead of
  # its remote branch, which is silent when the probes answer, so any claim of an
  # available update here was never established.
  home=$(make_home git-mute)
  work=$(git_fixture git-mute-repo)
  printf 'local only\n' > "$work/f4"
  git -C "$work" add f4
  git -C "$work" commit -qm four
  head_before=$(git -C "$work" rev-parse HEAD)

  # A git that answers everything except the object query, which never answers.
  dir="$TMP_ROOT/git-mute/bin"
  mkdir -p "$dir"
  cat > "$dir/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = cat-file ]; then
    sleep 30
    exit 0
  fi
done
exec $(command -v git) "\$@"
SH
  chmod 0755 "$dir/git"

  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  # The bound is wide enough that the earlier probes answer comfortably, so the
  # only probe that can hit it is the object query the fixture stalls. Asserting
  # that specific report keeps an unrelated timeout from passing this case for the
  # wrong reason.
  run_check "$home" "$(fixture_path "$dir")" "$out" FM_TOOL_UPDATE_PROBE_SECS=3
  report=$(cat "$out")
  assert_not_contains "$report" "update available" "a probe that never answered was reported as an available update"
  assert_contains "$report" "firstmate check unknown: $work did not answer whether it already has" "the stalled object query was not the reported failure"
  [ "$(git -C "$work" rev-parse HEAD)" = "$head_before" ] || fail "the check moved the watched repository's HEAD"
  pass "a git probe that does not answer is unknown, never an update"
}

test_a_stalled_repository_probe_is_not_reported_as_not_a_repository() {
  local home work dir out report
  # The very first git probe is bounded too. A clone on a stalled mount that
  # never answers must be reported as not answering, not as not being a git
  # repository, which is a diagnosis the probe never established.
  home=$(make_home git-stall)
  work=$(git_fixture git-stall-repo)
  git -C "$work" reset -q --hard HEAD~2

  dir="$TMP_ROOT/git-stall/bin"
  mkdir -p "$dir"
  cat > "$dir/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = rev-parse ]; then
    sleep 30
    exit 0
  fi
done
exec $(command -v git) "\$@"
SH
  chmod 0755 "$dir/git"

  write_config "$home" "{\"tools\":[{\"name\":\"firstmate\",\"git\":{\"repo\":\"$work\",\"remote\":\"origin\",\"branch\":\"main\"}}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out" FM_TOOL_UPDATE_PROBE_SECS=1
  report=$(cat "$out")
  assert_contains "$report" "firstmate check unknown: $work did not answer whether it is a git repository" "a repository probe that never answered was not reported as such"
  assert_not_contains "$report" "is not a git repository" "a repository probe that never answered was reported as not a repository"
  pass "a stalled repository probe is reported as no answer, not as not a repository"
}

# --- registry and reporting contract ----------------------------------------

test_absent_registry_is_silent() {
  local home out
  home=$(make_home no-config)
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  [ ! -s "$out" ] || fail "check spoke without a watched tool registry: $(cat "$out")"
  assert_absent "$home/state/.tool-updates" "check wrote a record without a registry"
  pass "no watched tool registry means no output at all"
}

test_malformed_registry_is_reported_not_ignored() {
  local home out
  home=$(make_home bad-config)
  printf 'not json at all\n' > "$home/config/watched-tools.json"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "watched tool registry: the watched tool registry is not valid JSON" "a malformed registry was silently ignored"

  printf '%s\n' '{"tools":[{"name":"herdr"}]}' > "$home/config/watched-tools.json"
  rm -f "$home/state/.tool-updates"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "tool herdr needs command, git, or both" "a tool entry with no update source was accepted"

  printf '%s\n' '{"tools":[{"name":"herdr","command":"herdr; rm -rf /"}]}' > "$home/config/watched-tools.json"
  rm -f "$home/state/.tool-updates"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "command must be a bare executable name" "a command name with shell characters was accepted"

  printf '%s\n' '{"tools":[{"name":"herdr","command":"herdr","announce_args":["--help"]}]}' > "$home/config/watched-tools.json"
  rm -f "$home/state/.tool-updates"
  run_check "$home" "$PATH" "$out"
  assert_contains "$(cat "$out")" "tool herdr announce_args needs announce_pattern" "a command to search with no pattern to search for was accepted"
  pass "a malformed registry is reported instead of quietly skipped"
}

test_findings_are_reported_once_until_they_change() {
  local home stale fresh out path
  home=$(make_home no-nag)
  stale="$TMP_ROOT/no-nag/old/bin"
  fresh="$TMP_ROOT/no-nag/new/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  path=$(fixture_path "$stale:$fresh")

  run_check "$home" "$path" "$out"
  assert_contains "$(cat "$out")" "not in effect" "the first sweep did not report the pending update"
  run_check "$home" "$path" "$out"
  [ ! -s "$out" ] || fail "the same pending update was reported twice: $(cat "$out")"

  # A changed finding is news again.
  make_copy "$fresh" "$TOOL" 'herdr 0.9.0'
  run_check "$home" "$path" "$out"
  assert_contains "$(cat "$out")" "0.9.0 is installed" "a changed finding was suppressed as a repeat"

  # Once the condition clears, the report clears with it, and a later return of
  # the same condition is reported again.
  make_copy "$stale" "$TOOL" 'herdr 0.9.0'
  run_check "$home" "$path" "$out"
  [ ! -s "$out" ] || fail "a cleared finding still produced a report: $(cat "$out")"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  run_check "$home" "$path" "$out"
  assert_contains "$(cat "$out")" "PATH resolves 0.8.0" "a returning finding was not reported again"
  pass "the same pending update is reported once, and a change is reported again"
}

test_an_overlong_report_says_it_was_cut() {
  local home out report i tools_json=
  # Many watched tools can outgrow one line. The report must say it was cut
  # rather than end mid-finding as if that were everything found.
  home=$(make_home long)
  for i in $(seq 1 30); do
    [ -z "$tools_json" ] || tools_json="$tools_json,"
    tools_json="$tools_json{\"name\":\"absent-tool-$i\",\"command\":\"fm-absent-fixture-$i\"}"
  done
  write_config "$home" "{\"tools\":[$tools_json]}"
  out="$home/out.txt"
  run_check "$home" "$PATH" "$out"
  report=$(cat "$out")
  assert_contains "$report" "[truncated]" "an over-long report was cut without saying so"
  [ "$(wc -l < "$out" | tr -d '[:space:]')" = 1 ] || fail "the cut report must still be exactly one line"
  pass "an over-long report is cut with the shared truncation marker"
}

test_a_finding_past_the_cut_is_still_reported() {
  local home stale fresh out report i tools_json=
  # Once a report is long enough to be cut, a new finding lands past the cut and
  # leaves the printed line unchanged. It still has to count as news, or the PATH
  # skew this check exists for would be suppressed for good on a busy home.
  home=$(make_home past-cut)
  stale="$TMP_ROOT/past-cut/mise/installs/herdr/latest/bin"
  fresh="$TMP_ROOT/past-cut/local/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  for i in $(seq 1 30); do
    [ -z "$tools_json" ] || tools_json="$tools_json,"
    tools_json="$tools_json{\"name\":\"absent-tool-$i\",\"command\":\"fm-absent-fixture-$i\"}"
  done
  out="$home/out.txt"
  write_config "$home" "{\"tools\":[$tools_json]}"
  run_check "$home" "$(fixture_path "$stale:$fresh")" "$out"
  assert_contains "$(cat "$out")" "[truncated]" "the first report was not long enough to be cut, so this case proves nothing"

  # The skew tool goes last, so its finding falls past the cut and the printed
  # line is byte identical to the one the first sweep already recorded.
  write_config "$home" "{\"tools\":[$tools_json,{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  run_check "$home" "$(fixture_path "$stale:$fresh")" "$out"
  report=$(cat "$out")
  [ -n "$report" ] || fail "a finding past the cut produced no report at all, so it can never reach the watcher"
  assert_contains "$report" "[truncated]" "the second report was not cut, so the finding was not past the cut"
  pass "a finding that lands past the cut is still reported as news"
}

test_probes_are_skipped_between_intervals() {
  local home dir out status now
  home=$(make_home cadence)
  dir="$TMP_ROOT/cadence/bin"
  make_copy "$dir" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  now=1700000000

  status=0
  FM_HOME="$home" PATH="$(fixture_path "$dir")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=900 FM_TOOL_UPDATE_NOW="$now" \
    "$CHECK" >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "first cadence run exit"
  assert_grep 'fm-tool-updates-v1' "$home/state/.tool-updates" "the first run did not record its sweep"

  # A finding appears, but the interval has not elapsed, so no probe runs.
  make_copy "$dir" "$TOOL" 'no version here'
  status=0
  FM_HOME="$home" PATH="$(fixture_path "$dir")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=900 FM_TOOL_UPDATE_NOW="$((now + 300))" \
    "$CHECK" >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "gated cadence run exit"
  [ ! -s "$out" ] || fail "a run inside the interval probed and spoke: $(cat "$out")"

  status=0
  FM_HOME="$home" PATH="$(fixture_path "$dir")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=900 FM_TOOL_UPDATE_NOW="$((now + 901))" \
    "$CHECK" >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "due cadence run exit"
  assert_contains "$(cat "$out")" "did not report a version" "the run after the interval did not probe"
  pass "probes run once per interval, not on every poll"
}

test_a_repeated_unknown_is_silent_until_the_result_changes() {
  local home first second log out now dir report
  home=$(make_home unknown-cadence)
  first="$home/first/bin"
  second="$home/second/bin"
  log="$home/probes.log"
  mkdir -p "$first" "$second"
  for dir in "$first" "$second"; do
    cat > "$dir/$TOOL" <<SH
#!/usr/bin/env bash
printf 'probed\n' >> '$log'
sleep 30
SH
    chmod 0755 "$dir/$TOOL"
  done
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  now=1700000000
  cadence_run() {  # <path> <epoch>
    local status=0
    FM_HOME="$home" PATH="$1" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=900 FM_TOOL_UPDATE_NOW="$2" \
      FM_TOOL_UPDATE_PROBE_SECS=1 "$CHECK" >"$out" 2>&1 || status=$?
    expect_code 0 "$status" "cadence run at $2"
  }

  cadence_run "$(fixture_path "$first")" "$now"
  assert_contains "$(cat "$out")" "herdr check unknown: $first/$TOOL" 'the first unknown was not reported'
  [ "$(wc -l < "$log" | tr -d '[:space:]')" = 1 ] || fail 'the first sweep did not probe exactly once'

  cadence_run "$(fixture_path "$first")" "$((now + 300))"
  [ ! -s "$out" ] || fail "an unknown sweep was retried inside the interval: $(cat "$out")"
  [ "$(wc -l < "$log" | tr -d '[:space:]')" = 1 ] || fail 'the unknown attempt did not stamp the cadence'

  cadence_run "$(fixture_path "$first")" "$((now + 901))"
  [ "$(wc -l < "$log" | tr -d '[:space:]')" = 2 ] || fail 'the unknown was not retried after the interval'
  [ ! -s "$out" ] || fail "a repeated identical unknown woke again: $(cat "$out")"

  cadence_run "$(fixture_path "$second")" "$((now + 1802))"
  assert_contains "$(cat "$out")" "herdr check unknown: $second/$TOOL" 'a different unknown stayed silent'

  make_copy "$second" "$TOOL" 'no version here'
  cadence_run "$(fixture_path "$second")" "$((now + 2703))"
  report=$(cat "$out")
  assert_contains "$report" "herdr check failed: $second/$TOOL did not report a version" 'unknown to known stayed silent'
  assert_not_contains "$report" 'check unknown' 'a known result still read as unknown'
  pass 'a repeated unknown is retried on the cadence silently and reports only when its result changes'
}

test_sweep_is_independent_of_watcher_inactivity() {
  local home stale fresh out report
  home=$(make_home no-sweep-cap)
  stale="$home/old/bin"
  fresh="$home/new/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$stale:$fresh")" "$out" FM_CHECK_TIMEOUT=1
  report=$(cat "$out")
  assert_contains "$report" 'herdr update not in effect' 'independent probe policy lost PATH skew'
  assert_not_contains "$report" 'sweep budget' 'a derived sweep budget still exists'
  pass 'tool sweeps do not derive a deadline from the watcher interval'
}

test_arm_disarm_and_help_print_no_calibration_noise() {
  local home action err
  home=$(make_home quiet-actions)
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  for action in arm disarm --help; do
    err="$home/stderr-$action"
    FM_HOME="$home" FM_DURATION_FILE="$home/empty-durations.jsonl" "$CHECK" "$action" > /dev/null 2> "$err" \
      || fail "$action failed: $(cat "$err")"
    [ ! -s "$err" ] || fail "$action printed calibration noise: $(cat "$err")"
  done
  pass 'arm, disarm and --help read no duration ledger and print nothing on stderr'
}

test_invalid_environment_and_action_refuse() {
  local home status
  home=$(make_home refuse)
  status=0
  FM_HOME="$home" FM_TOOL_UPDATE_INTERVAL=5 "$CHECK" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "too-small interval exit"
  status=0
  FM_HOME="$home" FM_TOOL_UPDATE_PROBE_SECS=0 "$CHECK" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "zero probe bound exit"
  status=0
  FM_HOME="$home" FM_TOOL_UPDATE_PROBE_SECS=00 "$CHECK" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "zero probe bound with a leading zero exit"
  status=0
  FM_HOME="$home" FM_TOOL_UPDATE_PROBE_SECS=invalid "$CHECK" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "invalid inactivity interval exit"
  status=0
  FM_HOME="$home" "$CHECK" sweep >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "unknown action exit"
  status=0
  FM_HOME="$home" "$CHECK" --help >/dev/null 2>&1 || status=$?
  expect_code 0 "$status" "help exit"
  pass "an out of range bound or unknown action refuses instead of guessing"
}

test_leading_zero_probe_bound_is_decimal() {
  local home dir out
  home=$(make_home leading-zero)
  dir="$TMP_ROOT/leading-zero/bin"
  # 08 is not an octal number, and a 2 s quiet probe outlasts a bound of 0 or 1.
  make_slow_copy "$dir" "$TOOL" 2
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  run_check "$home" "$(fixture_path "$dir")" "$out" FM_TOOL_UPDATE_PROBE_SECS=08
  [ ! -s "$out" ] || fail "a leading-zero probe bound was not read as 8 decimal seconds: $(cat "$out")"
  pass "a leading-zero probe bound is accepted as decimal seconds"
}

# --- arming through the existing watcher contract ----------------------------

test_arm_registers_the_check_and_disarm_removes_it() {
  local home dir status
  home=$(make_home arm)
  dir="$TMP_ROOT/arm/bin"
  make_copy "$dir" "$TOOL" 'herdr 0.8.2'
  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm without a registry exit"
  assert_absent "$home/state/tool-updates.check.sh" "arm wrote a check shim without a registry"

  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null || status=$?
  expect_code 0 "$status" "arm exit"
  assert_present "$home/state/tool-updates.check.sh" "arm did not write the check shim"
  assert_present "$home/state/tool-updates.check-trust" "arm did not register the check's bytes"
  [ "$(stat -c %a "$home/state/tool-updates.check.sh" 2>/dev/null || stat -f %Lp "$home/state/tool-updates.check.sh")" = 700 ] \
    || fail "the check shim is not mode 700"
  assert_grep 'fm-custom-check-v1' "$home/state/tool-updates.check-trust" "the trust binding has the wrong schema"

  # Arming twice must stay valid rather than invalidating its own binding.
  FM_HOME="$home" "$CHECK" arm >/dev/null || fail "arming twice failed"
  assert_grep 'fm-custom-check-v1' "$home/state/tool-updates.check-trust" "re-arming lost the trust binding"

  FM_HOME="$home" "$CHECK" disarm >/dev/null || fail "disarm failed"
  assert_absent "$home/state/tool-updates.check.sh" "disarm left the check shim behind"
  assert_absent "$home/state/tool-updates.check-trust" "disarm left the trust binding behind"
  assert_absent "$home/state/.tool-updates" "disarm left the report record behind"
  pass "arm registers a trusted check and disarm removes every trace"
}

test_arm_refuses_a_symlink_at_the_shim_path() {
  local home dir target mode status
  # A stale or hostile symlink at the shim path must be refused rather than
  # followed: following it would write the shim body into a file someone else
  # owns and then make that file executable.
  home=$(make_home arm-symlink)
  dir="$TMP_ROOT/arm-symlink/bin"
  make_copy "$dir" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  target="$TMP_ROOT/arm-symlink/not-the-shim.txt"
  printf 'a file the shim must not touch\n' > "$target"
  mode=$(stat -c %a "$target" 2>/dev/null || stat -f %Lp "$target")
  ln -s "$target" "$home/state/tool-updates.check.sh"

  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm over a symlink exit"
  [ "$(cat "$target")" = 'a file the shim must not touch' ] || fail "arm followed the symlink and overwrote its target"
  [ "$(stat -c %a "$target" 2>/dev/null || stat -f %Lp "$target")" = "$mode" ] || fail "arm changed the mode of the symlink's target"
  assert_absent "$home/state/tool-updates.check-trust" "arm registered a shim it refused to write"
  pass "a symlink at the shim path is refused instead of followed"
}

test_a_failed_registration_leaves_no_unregistered_shim() {
  local home dir target stale_shim status
  # An unregistered shim in state/ is not inert: the watcher rejects it every
  # cycle and wakes firstmate about unauthenticated state checks until someone
  # deletes it by hand. So a home that could not be armed has to come back to the
  # state it was in, and arm still has to say it failed.
  home=$(make_home arm-register-fail)
  dir="$TMP_ROOT/arm-register-fail/bin"
  make_copy "$dir" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  # A symlink at the trust path makes registration refuse, which is the shape any
  # register failure has from arm's side.
  target="$TMP_ROOT/arm-register-fail/not-the-trust.txt"
  printf 'a file the trust binding must not touch\n' > "$target"
  ln -s "$target" "$home/state/tool-updates.check-trust"

  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm with an unusable trust path exit"
  assert_absent "$home/state/tool-updates.check.sh" "a failed registration left an unregistered check shim behind"
  [ "$(cat "$target")" = 'a file the trust binding must not touch' ] || fail "arm wrote through the trust symlink"

  # A shim that was already there is only kept when its trust binding is still
  # intact. Here the binding is unusable, so putting the old bytes back would
  # leave exactly the unbound shim the watcher wakes about, and the home has to
  # end plainly not armed instead.
  stale_shim="$TMP_ROOT/arm-register-fail/shim-armed-earlier"
  printf '#!/usr/bin/env bash\n# a shim armed earlier\nexit 0\n' > "$stale_shim"
  cp "$stale_shim" "$home/state/tool-updates.check.sh"
  chmod 0700 "$home/state/tool-updates.check.sh"
  status=0
  FM_HOME="$home" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm over an existing shim with an unusable trust path exit"
  assert_absent "$home/state/tool-updates.check.sh" "a failed arm left a shim behind that no trust binding covers"
  pass "a failed registration never leaves a shim without a matching trust binding"
}

test_a_failed_rearm_leaves_no_shim_the_trust_binding_lost() {
  local home dir fake status
  # The register removes an existing trust binding when its own post-write check
  # fails, so an arm that fails there would leave a home that WAS armed holding a
  # shim with no binding, which the watcher rejects on every cycle. The home must
  # end plainly not armed instead.
  home=$(make_home arm-rearm-fail)
  dir="$TMP_ROOT/arm-rearm-fail/bin"
  make_copy "$dir" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  FM_HOME="$home" "$CHECK" arm >/dev/null || fail "the first arm failed"
  assert_present "$home/state/tool-updates.check-trust" "the first arm did not bind the shim"

  # A hash tool that answers with nothing makes the register write a binding it
  # then rejects, and it removes the old binding on the way out.
  fake="$TMP_ROOT/arm-rearm-fail/fake-hash"
  mkdir -p "$fake"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fake/shasum"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fake/sha256sum"
  chmod 0755 "$fake/shasum" "$fake/sha256sum"
  printf '#!/usr/bin/env bash\n# a shim armed earlier\nexit 0\n' > "$home/state/tool-updates.check.sh"
  chmod 0700 "$home/state/tool-updates.check.sh"

  status=0
  env FM_HOME="$home" PATH="$(fixture_path "$fake")" "$CHECK" arm >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "arm whose registration cannot hash exit"
  assert_absent "$home/state/tool-updates.check.sh" "a failed re-arm left a shim behind after the trust binding was removed"
  assert_absent "$home/state/tool-updates.check-trust" "the failed registration left a trust binding behind"
  pass "a re-arm that loses the trust binding leaves no shim behind"
}

test_arm_resolves_a_relative_home_into_the_shim() {
  local home stale fresh out status
  # The watcher runs the shim from its own working directory, so a relative home
  # has to be resolved before it is persisted. Otherwise the shim reads whatever
  # sits under the watcher's directory, finds no registry, and stays silent for
  # good.
  home=$(make_home arm-relative)
  stale="$TMP_ROOT/arm-relative/mise/bin"
  fresh="$TMP_ROOT/arm-relative/local/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"

  status=0
  (cd "$TMP_ROOT" && FM_HOME=arm-relative "$CHECK" arm >/dev/null 2>&1) || status=$?
  expect_code 0 "$status" "arm with a relative home exit"

  out="$home/out.txt"
  status=0
  (cd / && env -u FM_HOME PATH="$(fixture_path "$stale:$fresh")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=0 \
    "$home/state/tool-updates.check.sh" >"$out" 2>&1) || status=$?
  expect_code 0 "$status" "shim run from another directory exit"
  assert_contains "$(cat "$out")" "herdr update not in effect" "the shim read a different home than the one it was armed for"
  pass "a relative home is resolved before it is persisted into the shim"
}

test_armed_check_wakes_the_watcher_with_the_skew_report() {
  local home stale fresh out err status
  # End to end through the real watcher: the armed check must reach it as a
  # `check:` wake carrying the same PATH skew line, with no new machinery.
  home=$(make_home wake)
  stale="$TMP_ROOT/wake/mise/installs/herdr/latest/bin"
  fresh="$TMP_ROOT/wake/local/bin"
  make_copy "$stale" "$TOOL" 'herdr 0.8.0'
  make_copy "$fresh" "$TOOL" 'herdr 0.8.2'
  write_config "$home" "{\"tools\":[{\"name\":\"herdr\",\"command\":\"$TOOL\"}]}"
  FM_HOME="$home" "$CHECK" arm >/dev/null || fail "could not arm the watched tool check"

  out="$home/out.txt"
  err="$home/err.txt"
  status=0
  env FM_HOME="$home" PATH="$(fixture_path "$stale:$fresh")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_INTERVAL=0 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 \
    "$CHECKPOINT" --seconds 10 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "watcher checkpoint exit"
  assert_contains "$(cat "$out")" "check:" "the armed check did not reach the watcher as a check wake"
  assert_contains "$(cat "$out")" "tool updates: herdr update not in effect" "the wake did not carry the PATH skew report"
  pass "the armed check reaches the watcher as an ordinary check wake"
}

test_path_skew_is_reported_from_every_copy
test_newest_copy_first_on_path_is_silent
test_identical_versions_are_silent
test_one_copy_reached_twice_is_probed_once
test_unreadable_version_is_a_failure_not_a_pass
test_missing_command_is_reported
test_announced_update_is_reported_from_the_tool_itself
test_announced_update_already_installed_is_not_double_reported
test_announced_update_newer_than_installed_is_still_reported
test_announcement_is_read_from_a_second_command
test_unusable_announce_pattern_is_reported_not_read_as_silence
test_one_broken_pattern_does_not_blind_the_rest_of_the_sweep
test_progressing_version_probe_reaches_announcement
test_an_announcement_probe_that_does_not_answer_is_reported
test_quiet_tool_with_announce_pattern_is_silent
test_commits_behind_origin_are_reported
test_default_branch_is_detected_when_branch_is_omitted
test_default_branch_is_asked_of_the_remote_when_the_clone_has_no_record
test_current_and_ahead_repositories_are_silent
test_unusable_git_source_is_reported
test_unreadable_remote_is_not_reported_as_a_missing_branch
test_missing_branch_on_a_readable_remote_is_still_reported
test_git_probes_continue_after_an_unknown_command
test_a_git_probe_that_does_not_answer_is_not_an_update
test_a_stalled_repository_probe_is_not_reported_as_not_a_repository
test_absent_registry_is_silent
test_malformed_registry_is_reported_not_ignored
test_findings_are_reported_once_until_they_change
test_an_overlong_report_says_it_was_cut
test_a_finding_past_the_cut_is_still_reported
test_probes_are_skipped_between_intervals
test_a_repeated_unknown_is_silent_until_the_result_changes
test_sweep_is_independent_of_watcher_inactivity
test_arm_disarm_and_help_print_no_calibration_noise
test_invalid_environment_and_action_refuse
test_leading_zero_probe_bound_is_decimal
test_arm_registers_the_check_and_disarm_removes_it
test_arm_refuses_a_symlink_at_the_shim_path
test_a_failed_registration_leaves_no_unregistered_shim
test_a_failed_rearm_leaves_no_shim_the_trust_binding_lost
test_arm_resolves_a_relative_home_into_the_shim
test_armed_check_wakes_the_watcher_with_the_skew_report
