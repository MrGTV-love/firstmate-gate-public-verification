#!/usr/bin/env bash
# The optional home include config/branch-prompt-include.md for the supervision
# branch prompt (bin/fm-branch-prompt.sh). The prompt's own byte stability and
# content live in tests/fm-branch-supervision.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-branch-prompt-include)

# A home adds its own rules through config/branch-prompt-include.md: absent or
# blank leaves the prompt byte-identical, present text lands verbatim as the
# last section, and an unusable path refuses with no prompt on stdout.
test_branch_prompt_home_include_is_appended_last() {
  local home config base out rc last_heading
  home="$TMP_ROOT/prompt-include-home"
  config="$home/config"
  mkdir -p "$config"
  base=$(FM_HOME="$TMP_ROOT/prompt-include-none" "$ROOT/bin/fm-branch-prompt.sh") || fail "branch prompt failed without a home"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh") || fail "branch prompt failed without an include"
  [ "$out" = "$base" ] || fail "an absent include changed the branch prompt"
  printf ' \n\n' > "$config/branch-prompt-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh") || fail "branch prompt failed with a blank include"
  [ "$out" = "$base" ] || fail "a blank include changed the branch prompt"

  # shellcheck disable=SC2016 # The include is literal text and must never expand.
  printf '%s\n' 'Relaunch workers with `house-tool $(id)`.' > "$config/branch-prompt-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh") || fail "branch prompt failed with an include"
  case "$out" in
    "$base"*) ;;
    *) fail "the include did not leave the tracked prompt as an unchanged prefix" ;;
  esac
  # shellcheck disable=SC2016 # Literal include text.
  assert_contains "$out" 'Relaunch workers with `house-tool $(id)`.' "branch prompt did not carry the include verbatim"
  assert_contains "$out" "every other section of this prompt takes precedence" "include section lost its precedence line"
  last_heading=$(printf '%s\n' "$out" | grep '^# ' | tail -n 1)
  [ "$last_heading" = '# Home prompt additions' ] || fail "include was not the last section (got: $last_heading)"
  [ "$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh")" = "$out" ] || fail "branch prompt with an include is not byte-stable across runs"

  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$TMP_ROOT/prompt-include-empty-config" "$ROOT/bin/fm-branch-prompt.sh") \
    || fail "branch prompt failed under FM_CONFIG_OVERRIDE"
  [ "$out" = "$base" ] || fail "FM_CONFIG_OVERRIDE did not select the config directory"

  rm -f "$config/branch-prompt-include.md"
  mkdir "$config/branch-prompt-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh" 2>/dev/null); rc=$?
  expect_code 1 "$rc" "an unusable include path must stop the branch prompt"
  [ -z "$out" ] || fail "an unusable include still emitted a partial prompt"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-prompt.sh" 2>&1 >/dev/null)
  assert_contains "$out" "branch-prompt-include.md must be a readable regular file" "unusable include refusal did not name the file"
  pass "fm-branch-prompt.sh: the home prompt include lands last, verbatim, and refuses an unusable path"
}

test_branch_prompt_home_include_is_appended_last
