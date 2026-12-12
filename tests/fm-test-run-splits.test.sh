#!/usr/bin/env bash
# Split suites: every group of a split suite stays selectable and in its
# family, a change to a shared helper selects every group that sources it,
# and the partition checks below judge each split as a duplicate-free cover.
# Shared setup: tests/fm-test-run-helpers.sh.

# shellcheck source=tests/fm-test-run-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-test-run-helpers.sh"

test_supervision_groups_share_coverage_and_changed_selection() {
  local tmp repo listed script owner
  tmp=$(fm_test_tmproot fm-test-run-supervision-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-supervision-host-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '# wake-helpers.sh\n' >"$repo/tests/fm-supervision-host-helpers.sh"
  : >"$repo/tests/wake-helpers.sh"
  : >"$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  git -C "$repo" add tests .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-selection-fixture

  for owner in tests/fm-supervision-host-helpers.sh tests/wake-helpers.sh .pi/extensions/lib/fm-branch-dispatch.ts; do
    printf '\n' >>"$repo/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner failed supervision selection"
    for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner selects $script"
    done
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not widen to unrelated suites"
    git -C "$repo" add "$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-owner-change
  done
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --family afk)
  for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
    assert_contains "$listed" "tests/$script" "AFK family includes $script"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --family afk)
  done
  pass "both supervision groups retain family coverage and direct/transitive changed selection"

  for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-watch-triage-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '# wake-helpers.sh\n' >"$repo/tests/fm-watch-triage-helpers.sh"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm triage-selection-fixture
  for owner in tests/fm-watch-triage-helpers.sh tests/wake-helpers.sh; do
    printf '\n' >>"$repo/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner failed triage selection"
    for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner retains $script coverage"
    done
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not widen to unrelated suites"
    git -C "$repo" add "$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm triage-owner-change
  done
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --family watcher-wake-lock)
  for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
    assert_contains "$listed" "tests/$script" "watcher family retains $script"
  done
  pass "both triage groups retain watcher coverage and direct/transitive changed selection"
}

# A split moves shared setup into a sourced tests/*-helpers.sh. A source path
# that only such a helper names, directly or through another helper it sources,
# must still select every suite that sources it.
test_changed_selection_reaches_suites_through_sourced_helper() {
  local tmp repo listed script
  tmp=$(fm_test_tmproot fm-test-run-sourced-helper)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  : >"$repo/bin/fm-tasks-axi.sh"
  mkdir -p "$repo/tests/fixtures/demo-split"
  : >"$repo/tests/fixtures/demo-split/case.json"
  printf '# bin/fm-tasks-axi.sh\n# fm-demo-inner-helpers.sh\n' >"$repo/tests/fm-demo-split-helpers.sh"
  printf '# tests/fixtures/demo-split/case.json\n' >"$repo/tests/fm-demo-inner-helpers.sh"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-demo-split-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-demo-unrelated.test.sh"
  chmod +x "$repo/tests/fm-demo-unrelated.test.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm sourced-helper-fixture

  printf '\n' >>"$repo/bin/fm-tasks-axi.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a bin path named only by a sourced helper failed changed selection"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    assert_contains "$listed" "tests/$script" "bin/fm-tasks-axi.sh selects $script through its sourced helper"
  done
  assert_not_contains "$listed" "tests/fm-demo-unrelated.test.sh" "bin/fm-tasks-axi.sh must not widen to a suite that does not source the helper"
  git -C "$repo" add bin
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm sourced-helper-bin-change

  printf '{}\n' >"$repo/tests/fixtures/demo-split/case.json"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a fixture named only by a nested sourced helper failed changed selection"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    assert_contains "$listed" "tests/$script" "the demo-split fixture selects $script through its nested helper"
  done
  rm -rf "$tmp"
  pass "a path named only by a sourced or nested helper selects every suite that sources it"
}

test_captain_hold_groups_share_helper_changed_selection() {
  local tmp repo listed listed_alone script group
  local -a groups=(archive cleanup keyed-answers lifecycle reconcile sweep)
  tmp=$(fm_test_tmproot fm-test-run-captain-hold-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for group in "${groups[@]}"; do
    printf '#!/usr/bin/env bash\n# fm-captain-hold-lifecycle-helpers.sh\n' >"$repo/tests/fm-captain-hold-$group.test.sh"
    chmod +x "$repo/tests/fm-captain-hold-$group.test.sh"
  done
  printf '# helpers\n' >"$repo/tests/fm-captain-hold-lifecycle-helpers.sh"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm captain-hold-selection-fixture
  printf '\n' >>"$repo/tests/fm-captain-hold-lifecycle-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the captain-hold helper change failed selection"
  for group in "${groups[@]}"; do
    script=fm-captain-hold-$group.test.sh
    assert_contains "$listed" "tests/$script" "the shared helper change selects $script"
    listed_alone=$(cd "$repo" && bin/fm-test-run.sh --list "tests/$script")
    [ "$listed_alone" = "tests/$script" ] || fail "$script must be independently selectable: $listed_alone"
  done
  assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "the helper change must not widen to unrelated suites"
  rm -rf "$tmp"
  pass "every captain-hold group is independently selectable and the shared helper selects all of them"
}

# A split suite is judged against the code, never against a hand-kept case
# total. The harm a split can do is to lose or double a case while every
# remaining assertion still passes. That harm has three shapes, and each is
# derived from the files themselves: a case a group defines but does not
# register never runs, a case a group registers but does not define cannot
# run, and a case registered by two groups runs twice and hides a copy that
# should have moved. A case defined twice in one file loses its first body, so
# that is judged too. A group file missing from the list, or a stray script
# that declares the same registry, is the same loss one level up. A total
# added nothing to these and failed every PR that legitimately added a test;
# a deliberate deletion removes the definition and the registration together,
# which is a code-review fact rather than a split fault, so it passes.
#
# partition_problems <root> <array|array-nested|calls> <registry> <helper> <group>...
# prints one line per problem and nothing for an exact cover. In array mode each
# group file defines and registers its own cases in <registry>, and the two sets
# must be equal. Array-nested mode is for a suite whose registered case also
# calls smaller cases by name: a defined case that is not registered must then
# be called as a command from another line of its file, because a case nothing
# runs is the loss, while one a registered case runs is not. In both array
# modes no case may be defined by two groups, because a forgotten copy that a
# registered case still calls runs twice. Definitions inside a heredoc are
# fixture text for another script, never cases; a heredoc opener whose
# terminator never comes, or that opens again inside its own body, would hide
# the cases after it, so it is a problem named by file and line. In calls mode the cases live in <helper> and each
# listed script calls its share by bare name, optionally followed by
# "|| exit $?"; the helper's definitions are then the inventory and every one
# of them must be called by exactly one listed script.
partition_registered() {
  awk -v var="$2" '
    $0 ~ ("^[[:space:]]*" var "=\\(\\)") { next }
    $0 ~ ("^[[:space:]]*" var "\\+?=\\(") { inarr = 1; next }
    inarr && /^[[:space:]]*\)[[:space:]]*$/ { inarr = 0; next }
    inarr {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line ~ /^test_[A-Za-z0-9_]+$/) print line
    }
  ' "$1" | LC_ALL=C sort
}

partition_called() {
  sed -nE 's/^(test_[A-Za-z0-9_]+)([[:space:]]*\|\|[[:space:]]*exit[[:space:]]+\$\?)?[[:space:]]*$/\1/p' "$1" \
    | LC_ALL=C sort
}

partition_defined() {
  awk -v label="$2" '
    function opener(tag) {
      if (!match($0, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/) || substr($0, RSTART - 1, 1) == "<") return ""
      tag = substr($0, RSTART, RLENGTH)
      gsub(/^<<-?[[:space:]]*["\047]?|["\047]$/, "", tag)
      return tag
    }
    hd != "" {
      line = $0
      sub(/^\t+/, "", line)
      if (line == hd) { hd = ""; next }
      if (opener() == hd) printf "%s:%d: heredoc <<%s opens inside the <<%s heredoc from line %d, so the cases between are unjudged\n", label, NR, hd, hd, hdline
      next
    }
    match($0, /^test_[A-Za-z0-9_]+\(\)/) { print substr($0, 1, RLENGTH - 2) }
    (tag = opener()) != "" { hd = tag; hdline = NR }
    END { if (hd != "") printf "%s:%d: heredoc <<%s never closes, so the rest of the file is unjudged\n", label, hdline, hd }
  ' "$1" | LC_ALL=C sort
}

# partition_called_elsewhere <file> <case>: true when a non-comment line of the
# file runs the case as a command, alone or with arguments.
partition_called_elsewhere() {
  grep -qE "(^|[;{(|&])[[:space:]]*$2([[:space:]]|[;)]|$)" < <(grep -vE '^[[:space:]]*#' "$1")
}

partition_problems() {
  local root=$1 mode=$2 registry=$3 helper=$4 group file registered defined helper_defined seen='' all_defined='' dup name stray listed=''
  shift 4
  if [ "$mode" = calls ]; then
    helper_defined=$(partition_defined "$root/tests/$helper" "tests/$helper")
    printf '%s\n' "$helper_defined" | grep -vE '^(test_|$)' || true
    helper_defined=$(printf '%s\n' "$helper_defined" | grep '^test_' || true)
    for name in $(printf '%s\n' "$helper_defined" | uniq -d); do
      printf 'tests/%s defines %s twice\n' "$helper" "$name"
    done
    helper_defined=$(printf '%s\n' "$helper_defined" | uniq)
  fi
  for group in "$@"; do
    file=$root/tests/$group.test.sh
    listed=$(printf '%s\n%s' "$listed" "$file")
    if [ ! -f "$file" ]; then
      printf 'missing group file: tests/%s.test.sh\n' "$group"
      continue
    fi
    if [ "$mode" = calls ]; then
      registered=$(partition_called "$file")
      defined=$helper_defined
    else
      registered=$(partition_registered "$file" "$registry")
      defined=$(partition_defined "$file" "tests/$group.test.sh")
      printf '%s\n' "$defined" | grep -vE '^(test_|$)' || true
      defined=$(printf '%s\n' "$defined" | grep '^test_' || true)
      for name in $(printf '%s\n' "$defined" | uniq -d); do
        printf 'tests/%s.test.sh defines %s twice\n' "$group" "$name"
      done
      defined=$(printf '%s\n' "$defined" | uniq)
    fi
    if [ -z "$registered" ]; then
      printf 'tests/%s.test.sh registers no cases\n' "$group"
      continue
    fi
    for name in $registered; do
      grep -qx "$name" <<<"$defined" \
        || printf 'tests/%s.test.sh registers %s but does not define it\n' "$group" "$name"
    done
    if [ "$mode" != calls ]; then
      for name in $defined; do
        grep -qx "$name" <<<"$registered" && continue
        [ "$mode" = array-nested ] && partition_called_elsewhere "$file" "$name" && continue
        printf 'tests/%s.test.sh defines %s but does not register it\n' "$group" "$name"
      done
      all_defined=$(printf '%s\n%s\n' "$all_defined" "$defined")
    fi
    seen=$(printf '%s\n%s\n' "$seen" "$registered")
  done
  seen=$(printf '%s\n' "$seen" | grep '^test_' | LC_ALL=C sort || true)
  dup=$(printf '%s\n' "$seen" | uniq -d | tr '\n' ' ')
  [ -z "$dup" ] || printf 'registered in more than one group: %s\n' "$dup"
  dup=$(printf '%s\n' "$all_defined" | grep '^test_' | LC_ALL=C sort | uniq -d | tr '\n' ' ')
  [ -z "$dup" ] || printf 'defined in more than one group: %s\n' "$dup"
  if [ "$mode" = calls ]; then
    for name in $helper_defined; do
      grep -qx "$name" <<<"$seen" \
        || printf 'tests/%s defines %s but no listed script calls it\n' "$helper" "$name"
    done
    stray=$(grep -lE "^[[:space:]]*(\\.|source)[[:space:]].*${helper//./\\.}" "$root"/tests/*.test.sh 2>/dev/null || true)
  else
    stray=$(grep -lE "^[[:space:]]*${registry}\\+?=\\(" "$root"/tests/*.test.sh 2>/dev/null || true)
  fi
  for file in $stray; do
    case "$listed" in
      *"$file"*) ;;
      *) printf '%s uses the same suite but is not a listed group\n' "${file#"$root"/}" ;;
    esac
  done
}

assert_partition_exact() {
  local label=$1 problems
  shift
  problems=$(partition_problems "$ROOT" "$@")
  [ -z "$problems" ] \
    || fail "the $label groups do not partition their suite: $(printf '%s' "$problems" | tr '\n' ';')"
}

# partition_fixture_group <root> <group> <registry> "<registered>" "<defined>"
# writes one demo group file. The fixtures are built with printf, never a
# heredoc, so no line of this file starts a registry declaration that the stray
# group scan would mistake for a real suite.
partition_fixture_group() {
  local root=$1 group=$2 registry=$3 name file=$1/tests/$2.test.sh
  mkdir -p "$root/tests"
  { printf '%s=(\n' "$registry"; for name in $4; do printf '  %s\n' "$name"; done; printf ')\n'
    for name in $5; do printf '%s() { :; }\n' "$name"; done; } > "$file"
}

# partition_fixture_calls <root> <script> "<called>" ["|| exit $?"]
# writes a demo script that sources the demo helper and calls its share.
partition_fixture_calls() {
  local root=$1 script=$2 name file=$1/tests/$2.test.sh
  mkdir -p "$root/tests"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  { printf '. "$(dirname "$0")/demo-helpers.sh"\n'
    for name in $3; do printf '%s%s\n' "$name" "${4:+ $4}"; done; } > "$file"
}

# The partition checks must keep catching the harm they exist for and must stop
# failing a PR that merely adds a test. Each case builds a two-group fixture.
test_partition_checks_judge_loss_and_duplication() {
  local root problems g1_reg='test_a test_b'
  root=$(mktemp -d "${TMPDIR:-/tmp}/fm-partition.XXXXXX")
  array_problems() { partition_problems "$root" array demo_test_cases '' demo-one demo-two; }
  array_base() {
    rm -rf "$root/tests"
    partition_fixture_group "$root" demo-one demo_test_cases "$g1_reg" "$g1_reg"
    partition_fixture_group "$root" demo-two demo_test_cases 'test_c' 'test_c'
  }

  array_base
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "an exact cover was refused: $(array_problems)"; }

  # Adding one registered and defined case anywhere is not a partition fault.
  partition_fixture_group "$root" demo-two demo_test_cases 'test_c test_d' 'test_c test_d'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "adding a registered case was refused: $(array_problems)"; }

  # Removing a case's definition and registration together is a deliberate
  # deletion, which review sees; the partition check does not judge it.
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "a deliberate deletion was refused: $(array_problems)"; }

  # Moving a case between groups keeps the cover exact.
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a'
  partition_fixture_group "$root" demo-two demo_test_cases 'test_b test_c' 'test_b test_c'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "moving a case between groups was refused: $(array_problems)"; }

  array_base
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a test_b'
  problems=$(array_problems)
  assert_contains "$problems" "defines test_b but does not register it" "a defined but unregistered case must fail"

  array_base
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a test_b test_ghost' 'test_a test_b'
  problems=$(array_problems)
  assert_contains "$problems" "registers test_ghost but does not define it" "a registered but undefined case must fail"

  array_base
  partition_fixture_group "$root" demo-two demo_test_cases 'test_b test_c' 'test_b test_c'
  problems=$(array_problems)
  assert_contains "$problems" "registered in more than one group: test_b" "a case registered in two groups must fail"

  array_base
  printf '%s\n' 'test_b() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh defines test_b twice" "a case defined twice in one file must fail"

  array_base
  rm "$root/tests/demo-two.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "missing group file: tests/demo-two.test.sh" "a missing group file must fail"

  array_base
  partition_fixture_group "$root" demo-three demo_test_cases 'test_z' 'test_z'
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-three.test.sh uses the same suite but is not a listed group" "an unlisted group must fail"

  # A registered case may run smaller cases by name; only a case nothing runs
  # is lost. Definitions inside a heredoc are fixture text, not cases.
  nested_problems() { partition_problems "$root" array-nested demo_test_cases '' demo-one demo-two; }
  array_base
  printf '%s\n' 'test_a() { test_child; }' >> "$root/tests/demo-one.test.sh"
  sed -i.bak 's/^test_a() { :; }$//' "$root/tests/demo-one.test.sh"
  printf '%s\n' 'test_child() { :; }' >> "$root/tests/demo-one.test.sh"
  [ -z "$(nested_problems)" ] || { rm -rf "$root"; fail "a case run by a registered case was refused: $(nested_problems)"; }
  problems=$(array_problems)
  assert_contains "$problems" "defines test_child but does not register it" "the strict mode must still require registration"
  array_base
  printf '%s\n' 'test_orphan() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(nested_problems)
  assert_contains "$problems" "defines test_orphan but does not register it" "a case nothing runs must fail even in nested mode"
  array_base
  printf '%s\n' 'test_a() { echo "test_named"; }' 'test_named() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(nested_problems)
  assert_contains "$problems" "defines test_named but does not register it" "a case only named in a string must fail in nested mode"
  array_base
  printf '%s\n' 'test_a() { test_child; }' 'test_child() { :; }' >> "$root/tests/demo-one.test.sh"
  partition_fixture_group "$root" demo-two demo_test_cases 'test_c test_child' 'test_c test_child'
  problems=$(nested_problems)
  assert_contains "$problems" "defined in more than one group: test_child" "a copy left behind that a registered case still runs must fail"
  array_base
  printf '%s\n' "cat <<'SH'" 'test_fixture_only() { :; }' 'SH' >> "$root/tests/demo-one.test.sh"
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "a definition inside a heredoc was counted as a case: $(array_problems)"; }

  # A "<<WORD" in a comment or a string opens no heredoc, so a scan that treats
  # it as one must fail closed rather than skip the cases after it.
  array_base
  printf '%s\n' '# feed it with <<EOF when needed' 'test_hidden() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh:7: heredoc <<EOF never closes" "a comment heredoc opener must not hide a case"
  array_base
  printf '%s\n' 'echo "use <<DONE here"' 'test_hidden() { :; }' >> "$root/tests/demo-two.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-two.test.sh:5: heredoc <<DONE never closes" "a string heredoc opener must not hide a case"
  array_base
  printf '%s\n' "# the stub is written with <<'SH' below" 'test_hidden() {' "  cat > f <<'SH'" 'x' 'SH' '}' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh:9: heredoc <<SH opens inside the <<SH heredoc from line 7" "a false opener closed by a later real heredoc must not hide a case"

  calls_problems() { partition_problems "$root" calls '' demo-helpers.sh demo-one demo-two; }
  calls_base() {
    rm -rf "$root/tests"
    mkdir -p "$root/tests"
    { printf '%s() { :; }\n' test_a test_b test_c; } > "$root/tests/demo-helpers.sh"
    partition_fixture_calls "$root" demo-one 'test_a test_b'
    partition_fixture_calls "$root" demo-two 'test_c'
  }

  calls_base
  [ -z "$(calls_problems)" ] || { rm -rf "$root"; fail "an exact call cover was refused: $(calls_problems)"; }

  # A new helper case called by one script, and a call guarded by "|| exit $?".
  printf '%s() { :; }\n' test_d >> "$root/tests/demo-helpers.sh"
  partition_fixture_calls "$root" demo-two 'test_c test_d' '|| exit $?'
  [ -z "$(calls_problems)" ] || { rm -rf "$root"; fail "adding a called helper case was refused: $(calls_problems)"; }

  calls_base
  printf '%s() { :; }\n' test_d >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "defines test_d but no listed script calls it" "a helper case no script calls must fail"

  calls_base
  partition_fixture_calls "$root" demo-one 'test_a test_b test_ghost'
  problems=$(calls_problems)
  assert_contains "$problems" "registers test_ghost but does not define it" "a call to an undefined case must fail"

  calls_base
  partition_fixture_calls "$root" demo-two 'test_c test_a'
  problems=$(calls_problems)
  assert_contains "$problems" "registered in more than one group: test_a" "a case called by two scripts must fail"

  calls_base
  printf '%s() { :; }\n' test_a >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-helpers.sh defines test_a twice" "a helper case defined twice must fail"

  calls_base
  printf '%s\n' '# see <<EOF' 'test_z() { :; }' >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-helpers.sh:4: heredoc <<EOF never closes" "a helper heredoc opener must not hide a case"

  calls_base
  partition_fixture_calls "$root" demo-three 'test_a'
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-three.test.sh uses the same suite but is not a listed group" "an unlisted script sharing the helper must fail"

  rm -rf "$root"
  pass "the partition checks catch an unregistered, ghost, duplicated, or unlisted case and accept an added test"
}

# The teardown groups partition one suite: every case a group file
# defines is registered by that file, and no case is registered by two groups.
test_teardown_groups_register_each_case_once() {
  assert_partition_exact teardown array teardown_test_cases '' \
    fm-teardown fm-teardown-pipeline fm-teardown-locks fm-teardown-bundle fm-teardown-bundle-sweep fm-teardown-pool fm-teardown-pool-pending fm-teardown-pool-rerun fm-teardown-pool-nested \
    fm-teardown-cleanup fm-teardown-docker fm-teardown-retained fm-teardown-closeout fm-teardown-copy-closeout fm-teardown-by-path fm-teardown-by-path-edge fm-teardown-by-path-audit fm-teardown-kept-helper fm-teardown-kept-e2e fm-teardown-real-treehouse fm-teardown-pool-real-treehouse
  pass "the teardown groups are a duplicate-free cover, each case registered by the file that defines it"
}

# Each group must stay independently runnable and keep its lane coverage: the
# shared helper change selects all groups, and the pr-forge family still owns the
# landing and cleanup paths the former single file carried.
test_teardown_groups_share_helper_and_stay_selectable() {
  local tmp repo listed listed_alone family script group helper lock_helper
  local -a groups=(fm-teardown fm-teardown-pipeline fm-teardown-locks fm-teardown-bundle fm-teardown-bundle-sweep fm-teardown-pool fm-teardown-pool-pending fm-teardown-pool-rerun fm-teardown-pool-nested fm-teardown-cleanup fm-teardown-docker fm-teardown-retained fm-teardown-closeout fm-teardown-copy-closeout fm-teardown-by-path fm-teardown-by-path-edge fm-teardown-by-path-audit fm-teardown-kept-helper fm-teardown-kept-e2e fm-teardown-real-treehouse)
  helper=fm-teardown-helpers
  helper=$helper.sh
  lock_helper=git-lock-helpers
  lock_helper=$lock_helper.sh
  family=$("$RUNNER" --list --family pr-forge)
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$family" "tests/$script" "the pr-forge family must keep $script"
    listed_alone=$("$RUNNER" --list "tests/$script")
    [ "$listed_alone" = "tests/$script" ] || fail "$script must be independently selectable: $listed_alone"
  done
  tmp=$(fm_test_tmproot fm-test-run-teardown-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for group in "${groups[@]}"; do
    printf '#!/usr/bin/env bash\n# %s\n' "$helper" >"$repo/tests/$group.test.sh"
    chmod +x "$repo/tests/$group.test.sh"
  done
  printf '# helpers\n# %s\n' "$lock_helper" >"$repo/tests/$helper"
  printf '# lock helpers\n' >"$repo/tests/$lock_helper"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm teardown-selection-fixture
  printf '\n' >>"$repo/tests/$helper"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the teardown helper change failed selection"
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$listed" "tests/$script" "the shared teardown helper change must select $script"
  done
  # The reference scan selects each suite naming the helper, never their whole
  # pr-forge family: exactly the groups in this fixture.
  expected=$(printf 'tests/%s.test.sh\n' "${groups[@]}" | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "the teardown helper change must select exactly its groups; got: $(printf '%s\n' "$listed" | tr '\n' ' ')"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm teardown-helper-change
  printf '\n' >>"$repo/tests/$lock_helper"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the git lock helper change failed selection"
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$listed" "tests/$script" "the git lock helper change must select $script through the teardown helper"
  done
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "the git lock helper change must select exactly the pr-forge family; got: $(printf '%s\n' "$listed" | tr '\n' ' ')"
  rm -rf "$tmp"
  pass "every teardown group stays independently selectable, the shared and git lock helpers select its pr-forge family, and pr-forge keeps them"
}

# The control-relaunch groups partition one suite: every case a
# group file defines is registered by that file or run as a command from another
# line of it (the omp adoption cases), and no case is registered by two groups.
test_control_relaunch_groups_partition_one_inventory() {
  assert_partition_exact control-relaunch array-nested control_relaunch_test_cases '' fm-control-relaunch fm-control-relaunch-recovery fm-control-relaunch-backends fm-control-relaunch-primary fm-control-relaunch-adopt fm-control-relaunch-provision fm-control-relaunch-real-treehouse fm-disk-floor-relaunch fm-control-rerecord-slot fm-control-rerecord-slot-hardening fm-control-rerecord-slot-controls
  pass "the control-relaunch groups are a duplicate-free cover, each case registered by the file that defines it"
}

# The watch-triage cases live in tests/fm-watch-triage-helpers.sh and are called
# by tests/fm-watch-triage.test.sh and its waits and pause groups. Every case the
# helper defines must be called by exactly one of those scripts, and every
# call must name a defined case, so a case moved between them is fine and a case
# called by none (or twice) is not.
test_watch_triage_waits_groups_partition_one_inventory() {
  assert_partition_exact watch-triage calls '' fm-watch-triage-helpers.sh fm-watch-triage fm-watch-triage-waits fm-watch-triage-waits-declared fm-watch-triage-waits-wedge fm-watch-triage-waits-pauses fm-watch-triage-waits-away fm-watch-pause-ceiling fm-watch-paused-supersession
  pass "the watch-triage scripts call each helper-defined case exactly once"
}

# Every new group must stay independently runnable and keep its lane coverage.
test_split_suites_stay_selectable_in_their_families() {
  local watcher backend group script listed
  local -a control_groups=(fm-control-relaunch fm-control-relaunch-recovery fm-control-relaunch-backends)
  local -a waits_groups=(fm-watch-triage-waits fm-watch-triage-waits-declared fm-watch-triage-waits-wedge fm-watch-triage-waits-pauses fm-watch-triage-waits-away)
  watcher=$("$RUNNER" --list --family watcher-wake-lock)
  backend=$("$RUNNER" --list --family backend-dispatch)
  for group in "${waits_groups[@]}"; do
    script=$group.test.sh
    assert_contains "$watcher" "tests/$script" "the watcher-wake-lock family must keep $script"
    listed=$("$RUNNER" --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
  done
  for group in "${control_groups[@]}"; do
    script=$group.test.sh
    assert_contains "$backend" "tests/$script" "the backend-dispatch family must keep $script"
    listed=$("$RUNNER" --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
  done
  pass "every split group is independently selectable and keeps its lane family"
}

# The fm-pr-merge groups partition one former suite: every case a group
# file defines is registered by that file, and no case is registered by two
# groups.
test_pr_merge_groups_partition_one_inventory() {
  assert_partition_exact fm-pr-merge array pr_merge_test_cases '' fm-pr-merge fm-pr-merge-forges fm-pr-merge-checks fm-pr-merge-taskless fm-pr-merge-mixed-family fm-guard-readiness-merge fm-pr-auto-review-defaults fm-enforcement-plane-owned-paths
  pass "the fm-pr-merge groups are a duplicate-free cover, each case registered by the file that defines it"
}

# The four fm-lint groups partition one former suite: every case a group file
# defines is registered by that file, and no case is registered by two groups.
test_fm_lint_groups_partition_one_inventory() {
  assert_partition_exact fm-lint array fm_lint_test_cases '' fm-lint fm-lint-policy fm-lint-slots fm-lint-report
  pass "the fm-lint groups are a duplicate-free cover, each case registered by the file that defines it"
}

runner_test_cases=(
test_supervision_groups_share_coverage_and_changed_selection
test_changed_selection_reaches_suites_through_sourced_helper
test_captain_hold_groups_share_helper_changed_selection
test_partition_checks_judge_loss_and_duplication
test_teardown_groups_register_each_case_once
test_teardown_groups_share_helper_and_stay_selectable
test_control_relaunch_groups_partition_one_inventory
test_watch_triage_waits_groups_partition_one_inventory
test_split_suites_stay_selectable_in_their_families
test_pr_merge_groups_partition_one_inventory
test_fm_lint_groups_partition_one_inventory
)
runner_cases_run "$@"
