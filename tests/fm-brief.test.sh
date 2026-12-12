#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job carry the real cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted its header terminator"
  assert_contains "$help" "<!-- dispatch-never-send:start -->" "fm-brief.sh --help omitted the never-send start marker"
  assert_contains "$help" "<!-- dispatch-never-send:end -->" "fm-brief.sh --help omitted the never-send end marker"
  assert_contains "$help" "# dispatch-never-send marked-sections" "fm-brief.sh --help omitted the never-send opt-in"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    expected_mode=$mode
    [ "$mode" != no-mistakes ] || expected_mode=direct-PR
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    grep -qx "Delivery contract: mode=$expected_mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_grep "{FIRSTMATE_SPEC}" "$brief" "$id: brief missing the {FIRSTMATE_SPEC} placeholder"
    assert_grep "## Captain's intent" "$brief" "$id: brief missing Captain's intent subsection"
    assert_grep "## Firstmate spec" "$brief" "$id: brief missing Firstmate spec subsection"
    assert_grep 'never a bare number such as "PR 108"' "$brief" "$id: brief missing the full-PR-URL rule"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

# --reconciled-source binds a local-only brief to the exact declaration bytes
# bin/fm-spawn.sh --reconciled-source judges; it approves nothing itself.
test_reconciled_source_token() {
  local home decl out rc brief sha
  home="$TMP_ROOT/rs-brief-home"
  write_registry "$home"
  decl="$TMP_ROOT/rs-declaration.json"
  printf '{"version": 1}\n' > "$decl"
  sha=$(shasum -a 256 < "$decl" | awk '{print $1}')
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-rs-a1 some-proj --mode local-only --reconciled-source "$decl" 2>&1); rc=$?
  expect_code 0 "$rc" "a local-only brief with --reconciled-source must scaffold: $out"
  brief="$home/data/brief-rs-a1/brief.md"
  grep -qx "Delivery contract: mode=local-only reconciled-source=$sha" "$brief" \
    || fail 'the brief did not bind the declaration sha256 on its contract line'
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-rs-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-rs-bad/brief.md" ] || fail "$label left a brief behind"
  done <<ROWS
a publishing mode|--mode direct-PR --reconciled-source $decl|applies only to a local-only ship brief
a base branch|--mode local-only --base-branch main --reconciled-source $decl|cannot ship mode=local-only
a repeated declaration|--mode local-only --reconciled-source $decl --reconciled-source $decl|given 2 times
a missing declaration|--mode local-only --reconciled-source $TMP_ROOT/absent.json|is not a readable file
a scout|--scout --reconciled-source $decl|applies only to a local-only ship brief
ROWS
  pass "fm-brief.sh: --reconciled-source binds the declaration sha256 only on a local-only ship brief"
}

# --forge forgejo is the Forgejo value of the project's registered forge binding
# (bin/fm-project-mode.sh --forge), passed at intake exactly like --mode. It
# names tea instead of gh-axi in the ship brief's forge-CLI rule and in the
# direct-PR Definition of done's own open-a-PR line, and it marks the delivery
# contract line so bin/fm-spawn.sh can check it against the registry. A brief
# with no --forge renders the unchanged gh-axi wording. The forge is a ship
# input only, and the closed set refuses anything else.
test_forge_selection_renders_correct_cli() {
  local home brief out rc
  home="$TMP_ROOT/forge-home"
  mkdir -p "$home/data"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-default some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "a ship brief with no --forge should still scaffold"
  brief="$home/data/brief-forge-default/brief.md"
  assert_grep "3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations." "$brief" \
    "a brief with no --forge must render the exact pre-existing gh-axi Rule 3 line"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `gh-axi`' "$brief" \
    "a direct-PR brief with no --forge must still tell the worker to open the PR with gh-axi"
  grep -qx "Delivery contract: mode=direct-PR" "$brief" \
    || fail "a brief with no --forge must keep the bare delivery contract line"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-forgejo some-proj --mode direct-PR --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a direct-PR ship brief"
  brief="$home/data/brief-forge-forgejo/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "--forge forgejo must render the tea Rule 3 line"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `tea`' "$brief" \
    "--forge forgejo's direct-PR DOD must tell the worker to open the PR with tea"
  grep -qx "Delivery contract: mode=direct-PR forge=forgejo" "$brief" \
    || fail "--forge forgejo must mark the delivery contract line for the spawn's registry check"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "--forge forgejo's direct-PR DOD must read the draft state back with tea"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'remove that prefix with `tea pulls edit <number>' "$brief" \
    "--forge forgejo's direct-PR DOD must clear a draft with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi to clear a draft"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-nm some-proj --mode no-mistakes --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a no-mistakes ship brief"
  brief="$home/data/brief-forge-nm/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "a no-mistakes --forge forgejo brief must render the tea Rule 3 line"
  grep -qx "Delivery contract: mode=direct-PR forge=forgejo" "$brief" \
    || fail "a collapsed --forge forgejo brief must mark the delivery contract line"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "a no-mistakes --forge forgejo DOD must read the draft state back with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi to clear a draft"

  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-forge-bad/brief.md" ] || fail "$label left a brief behind"
  done <<'ROWS'
a value outside the closed set|--mode direct-PR --forge gitlab|expected none, gerrit, or forgejo
the removed github value|--mode direct-PR --forge github|expected none, gerrit, or forgejo
forgejo on local-only|--mode local-only --forge forgejo|cannot ship mode=local-only
a shape on forgejo|--mode direct-PR --forge forgejo --shape squash|--shape applies only with --forge gerrit
forgejo on a scout|--scout --forge forgejo|apply only to ship briefs
ROWS

  pass "fm-brief.sh: --forge forgejo names tea in Rule 3, the direct-PR DOD, and the draft read-back, marks the delivery contract, and the closed set refuses everything else"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||ship briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of direct-PR, pr, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|use direct-PR (or pr)
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode local-only >/dev/null 2>&1 \
    || fail "explicit local-only brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=local-only" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's merge authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to ship briefs
mode on a secondmate charter|brief-refused-b4 --secondmate --no-projects --mode no-mistakes|--mode applies only to ship briefs
ROWS
  pass "fm-brief.sh: --yolo and scout/secondmate --mode are refused, never silently dropped"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# A PR-based ship must not report done on a draft, which cannot be merged; a
# lane that deliberately holds a draft declares a wait instead. local-only opens
# no PR, so it must not carry the requirement.
test_pr_based_dod_requires_non_draft() {
  local home mode id brief
  home="$TMP_ROOT/draft-dod-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="brief-draft-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$mode: brief was not scaffolded"
    if [ "$mode" = local-only ]; then
      assert_no_grep "isDraft" "$brief" "$mode: a branch-only delivery must not require a non-draft PR"
      continue
    fi
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`' "$brief" \
      "$mode: done must require reading the PR back from the forge as non-draft"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'mark it ready with `gh-axi pr ready <number>`' "$brief" \
      "$mode: a draft must be marked ready before done"
    assert_grep "If you deliberately keep the PR a draft, append \`paused" "$brief" \
      "$mode: a deliberate draft must declare a wait instead of done"
  done
  pass "fm-brief.sh: PR-based done requires a non-draft PR; a deliberate draft declares a wait"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief spelling
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  for spelling in 'Captain:' "Captain's words:" "Captain's ask:" "Captain's intent:" 'Captain,'; do
    assert_no_grep "$spelling" "$brief" "rendered intent contract still teaches operator-address labels"
  done
  assert_grep "Delivery contract: mode=direct-PR" "$brief" \
    "legacy --mode no-mistakes must collapse to direct-PR"
  assert_no_grep "Firstmate will then instruct you to run /no-mistakes" "$brief" \
    "retired no-mistakes pipeline instructions must not appear in direct-PR brief"
  pass "fm-brief.sh: legacy --mode no-mistakes collapses to direct-PR with clean wording"
}

test_no_mistakes_dod_green_detection() {
  local home id brief
  home="$TMP_ROOT/green-detection-home"
  mkdir -p "$home/data"
  id="brief-green-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Do NOT run /no-mistakes." "$brief" \
    "collapsed direct-PR brief must forbid running /no-mistakes"
  pass "fm-brief.sh: collapsed direct-PR brief forbids /no-mistakes"
}

test_ask_user_escalation_format() {
  local home id brief mode other_id other_brief
  home="$TMP_ROOT/ask-user-home"
  mkdir -p "$home/data"
  id="brief-ask-user-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"

  assert_no_grep "nm-<run>-findings.txt" "$brief" \
    "collapsed ship brief must not receive retired no-mistakes ask-user escalation format"

  other_id="brief-no-ask-user-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --scout >/dev/null 2>&1
  other_brief="$home/data/$other_id/brief.md"
  assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
    "scout brief received a no-mistakes-only decision case"

  for mode in direct-PR local-only; do
    other_id="brief-no-ask-user-$(printf '%s' "$mode" | tr '[:upper:]' '[:lower:]')"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --mode "$mode" >/dev/null 2>&1
    other_brief="$home/data/$other_id/brief.md"
    assert_no_grep "nm-<run>-findings.txt" "$other_brief" \
      "$mode brief received a no-mistakes-only escalation format"
    assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
      "$mode brief received a no-mistakes-only decision case"
  done

  pass "fm-brief.sh: retired no-mistakes ask-user snapshot format is omitted across all brief modes"
}

# The project-memory section bounds crewmate edits of a project's AGENTS.md or
# CLAUDE.md to corrections of factually wrong information - including wrong
# information the task itself introduced - and never invites additions of
# missing knowledge, because those files tax every agent session of the project.
test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "loaded into every agent session" "$brief" \
    "project-memory contract lost the per-session cost rationale"
  assert_grep "only to correct information that is factually wrong" "$brief" \
    "project-memory contract lost the corrections-only bound"
  assert_grep "including information your own change made wrong" "$brief" \
    "project-memory contract lost the self-inflicted correction case"
  assert_grep "never to add knowledge because it is missing" "$brief" \
    "project-memory contract still permits additions of missing knowledge"
  assert_no_grep "if this task produced durable project-intrinsic knowledge" "$brief" \
    "project-memory contract still invites additions for durable knowledge"
  assert_grep "A correction edits only the wrong text: do not run \`$ROOT/bin/fm-ensure-agents-md.sh\`" "$brief" \
    "project-memory contract no longer forbids the ensure helper on a correction"
  pass "fm-brief.sh: ship project-memory wording bounds edits to corrections of wrong information"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required \`--session \"\$HERDR_LAB_SESSION\"\` as a Herdr option, before any \`--\` delimiter" "$brief" \
    "Herdr lab brief missing the per-call session option contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "records the live default session before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

# Regression (issue #2575): the crew-brief-authoring skill and this script's own help tell
# firstmate to fill `{TASK}` and `{FIRSTMATE_SPEC}`. The unguarded Herdr gate used
# to quote `{TASK}` in its own prose, so that documented global replace spliced
# the whole task body into the middle of the gate's sentence - silently
# destroying the one contract that exists precisely because the scaffold cannot
# see the task text. Each placeholder must exist only at its genuine fill site,
# so the documented fill leaves the gate intact and each body appears once.
test_documented_global_replace_leaves_the_herdr_gate_intact() {
  local home id brief kind count content filled body spec
  home="$TMP_ROOT/task-fill-site-home"
  mkdir -p "$home/data"
  body='Restart the herdr session, then profile it'
  spec='Use the isolated lab helper for every lifecycle call'
  for kind in ship scout; do
    id="brief-fill-site-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    count=$(grep -c -F '{TASK}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {TASK} fill site, found $count"
    count=$(grep -c -F '{FIRSTMATE_SPEC}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {FIRSTMATE_SPEC} fill site, found $count"
    content=$(cat "$brief")
    filled=${content//'{TASK}'/$body}
    filled=${filled//'{FIRSTMATE_SPEC}'/$spec}
    count=$(printf '%s\n' "$filled" | grep -c -F "$body")
    [ "$count" = 1 ] \
      || fail "$kind brief: the documented {TASK} replace duplicated the intent body $count times"
    count=$(printf '%s\n' "$filled" | grep -c -F "$spec")
    [ "$count" = 1 ] \
      || fail "$kind brief: the {FIRSTMATE_SPEC} replace duplicated the spec body $count times"
    printf '%s\n' "$filled" | grep -qF 'this scaffold cannot inspect the task text' \
      || fail "$kind brief: the Herdr safety gate did not survive the documented fill"
  done
  pass "fm-brief.sh: the documented {TASK} and {FIRSTMATE_SPEC} fills cannot corrupt the Herdr safety gate"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep '# The captain and the parent channel' "$brief" \
    "secondmate charter lost the parent-channel section"
  assert_grep 'Nobody reads this chat' "$brief" \
    "secondmate charter no longer says the chat is unread"
  assert_grep 'in this home it IS the captain' "$brief" \
    "secondmate charter no longer names the parent channel as the captain"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_secondmate_marked_request_reporting_contract() {
  local home brief
  home="$TMP_ROOT/marked-request-reporting-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused \
    FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" marked-request-reporting --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/marked-request-reporting/brief.md"

  assert_grep 'A marked request requires one correlated answer after the work' "$brief" \
    "secondmate charter did not require the correlated answer after the work"
  assert_grep 'does not require a separate receipt or start acknowledgement' "$brief" \
    "secondmate charter did not reject a separate receipt/start acknowledgement"
  assert_grep "Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started." "$brief" \
    "secondmate charter did not forbid a generic working acknowledgement"
  assert_no_grep "Give every routed-work phase a stable key: open it with \`working" "$brief" \
    "secondmate charter retained the unconditional working opener"
  assert_grep 'When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above' "$brief" \
    "secondmate charter did not limit keyed phases to reportable material changes"
  assert_grep "If its first reportable event is \`working [key=<work-slug>]: {material phase}\`" "$brief" \
    "secondmate charter lost keyed working syntax for a reportable material phase"
  assert_grep "use the same key on its later \`paused\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event" "$brief" \
    "secondmate charter lost same-key closure for a reportable material phase"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter lost resolved closure for a keyed material phase"

  assert_grep 'include that exact token in your parent status reply' "$brief" \
    "secondmate charter lost correlated parent results"
  assert_grep 'bin/fm-secondmate-report.sh <verb> <corr_id> <note>' "$brief" \
    "secondmate charter lost the mechanical helper invocation"
  assert_grep 'do not pass a status path' "$brief" \
    "secondmate charter still tells the mate to pass a hand path to the helper"
  assert_grep 'For a terse result, a status line is the whole answer.' "$brief" \
    "secondmate charter lost terse result reporting"
  assert_grep 'append a status line that points to that doc' "$brief" \
    "secondmate charter lost detailed document pointers"
  assert_grep 'Report only true captain-relevant outcomes or a declared external wait' "$brief" \
    "secondmate charter lost declared external waits"
  assert_grep 'a captain decision, a real blocker, a failure, work ready for review, or work you landed' "$brief" \
    "secondmate charter lost decisions, blockers, failures, ready outcomes, or landed work"
  # Under standing merge authority nothing is ever "ready for review", so the
  # landed merge is the trigger a charter without this line silently omits.
  assert_grep 'a merge you performed yourself under standing merge authority and one the captain merged on the forge' "$brief" \
    "secondmate charter did not name a landed merge as a reporting trigger"
  assert_grep 'States: working, needs-decision, blocked, paused, done, failed.' "$brief" \
    "secondmate charter changed the preserved status vocabulary"
  pass "fm-brief.sh: marked requests avoid generic acknowledgements and preserve material reporting"
}

test_secondmate_directory_paths_are_absolute_and_output_is_stable() {
  local root home data_override state_override brief baseline err status
  root="$TMP_ROOT/relative-directory-inputs"
  mkdir -p "$root"
  root=$(cd "$root" && pwd -P)
  home="$root/home"
  data_override="$root/data-override"
  state_override="$root/state-override"
  mkdir -p "$home/data" "$home/state" "$data_override" "$state_override" \
    "$root/cdpath/home/data" "$root/cdpath/home/state" \
    "$root/cdpath/data-override" "$root/cdpath/state-override"

  brief="$home/data/relative-home/brief.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-home-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_HOME changed charter bytes compared with the same absolute home"
  assert_grep "fm-status-append.sh' '$home/state/relative-home.status'" "$brief" \
    "relative FM_HOME did not render an absolute secondmate status path"

  brief="$home/data/relative-state/brief.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-state-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_STATE_OVERRIDE=state-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_STATE_OVERRIDE changed charter bytes compared with the same absolute state directory"
  assert_grep "fm-status-append.sh' '$state_override/relative-state.status'" "$brief" \
    "relative FM_STATE_OVERRIDE did not render an absolute secondmate status path"

  brief="$data_override/relative-data/brief.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$data_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-data-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_DATA_OVERRIDE=data-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_DATA_OVERRIDE changed charter bytes compared with the same absolute data directory"
  assert_grep "fm-status-append.sh' '$home/state/relative-data.status'" "$brief" \
    "relative FM_DATA_OVERRIDE changed the absolute default status path"

  err="$root/unresolved.err"
  (
    cd "$root" || exit 1
    FM_HOME=missing-home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-home --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_HOME must fail"
  assert_grep "FM_HOME directory cannot be resolved: missing-home" "$err" \
    "unresolved relative FM_HOME did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_STATE_OVERRIDE=missing-state FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-state --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_STATE_OVERRIDE must fail"
  assert_grep "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" "$err" \
    "unresolved relative FM_STATE_OVERRIDE did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_DATA_OVERRIDE=missing-data FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-data --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_DATA_OVERRIDE must fail"
  assert_grep "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" "$err" \
    "unresolved relative FM_DATA_OVERRIDE did not fail loudly"

  pass "fm-brief.sh: relative directory inputs ignore CDPATH, render stable absolute charter paths, or fail loudly"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief append now epoch templates template line signals
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship:no-mistakes ship:direct-PR ship:local-only scout secondmate; do
    id="brief-pause-verb-${kind//:/-}"
    case "$kind" in
      ship:*)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode "${kind#ship:}" >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    # Fill the scaffold's generated status-append command the way a worker does
    # and run it. The stamp must be a value the worker supplies, so the command
    # may not carry an unevaluated substitution that a file-write tool would
    # copy through verbatim.
    # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
    append=$(sed -n '/`[^`]*fm-status-append\.sh[^`]*{state}/s/.*`\([^`]*fm-status-append\.sh[^`]*\)`.*/\1/p' "$brief")
    now=$(date +%s)
    append=${append//\{state\}/done}
    append=${append//\{one short line\}/test event}
    append=${append//<epoch>/$now}
    case "$append" in
      *"\$("*) fail "$kind scaffold left an unevaluated command in its status-append line" ;;
    esac
    mkdir -p "$home/state"
    bash -c "$append" || fail "generated status command failed"
    epoch=$(bash -c '. "$1"; status_line_at_epoch "$(cat "$2")"' _ \
      "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
    [ "$epoch" = "$now" ] || fail "$kind scaffold did not record the worker's event time"
    # Every status signal the brief instructs a worker to append is a template
    # the worker fills in and writes verbatim, with or without a shell, not only
    # rule 4's echo: substitute each one's named placeholders and read the stamp
    # back. Extracting by "append" as well as by the stamp means dropping a stamp
    # from any instruction fails here rather than shrinking the set.
    templates=$(grep -o -e "append \`[^\`]*: [^\`]*\`" \
      -e "\`[^\`]*\[at=<epoch>\][^\`]*\`" "$brief" \
      | sed 's/^append //' | tr -d '`' | sort -u)
    signals=0
    while IFS= read -r template; do
      [ -n "$template" ] || continue
      case "$template" in
        'echo "'*) template=${template#echo \"}; template=${template%%\" >>*} ;;
      esac
      case "$template" in
        *"\$("*) fail "$kind signal embeds an unevaluated command: $template" ;;
      esac
      now=$(date +%s)
      line=${template//\{state\}/done}
      line=${line//<epoch>/$now}
      line=$(printf '%s' "$line" \
        | sed -e 's/{[^}]*}/one short line/g' -e 's/<[^>]*>/slug/g')
      epoch=$(bash -c '. "$1"; status_line_at_epoch "$2"' _ \
        "$ROOT/bin/fm-classify-lib.sh" "$line")
      [ "$epoch" = "$now" ] || fail "$kind signal carries no worker-written stamp: $template"
      signals=$((signals + 1))
    done <<SIGNALS
$templates
SIGNALS
    [ "$signals" -ge 4 ] \
      || fail "$kind brief instructed only $signals stamped status signals"
    if [ "$kind" = secondmate ]; then
      assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
        "$kind brief did not render the configured pause verb in its states list"
    else
      assert_grep "States: working, needs-decision, blocked, spec-conflict, awaiting, done, failed." "$brief" \
        "$kind brief did not render the configured pause verb in its states list"
    fi
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_ship_and_scout_teach_validation_round_pause() {
  local home kind id brief
  home="$TMP_ROOT/validation-round-pause-home"
  mkdir -p "$home/data" "$home/config"

  for kind in ship scout; do
    id="brief-validation-round-pause-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "your own validation round, which you declare once just before its blocking hold" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait before holding it"
    assert_grep "append \`paused:\` once just before its first blocking command, then stay in the command" "$brief" \
      "$kind brief's Waiting section does not declare the validation round once and then hold it"
    assert_no_grep "is not a \`paused:\` wait" "$brief" \
      "$kind brief still tells workers never to declare a wait they hold in a command"
    assert_grep "your own validation round" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait"
    assert_grep 'Before ending your turn with your own background shell or monitor still running' "$brief" \
      "$kind brief did not require declaring a background-work wait"
    assert_grep 'before waiting on your own pipeline run or a long foreground command' "$brief" \
      "$kind brief did not require declaring a pipeline or foreground wait"
    assert_grep 'Firstmate may still raise one first-sight alert' "$brief" \
      "$kind brief incorrectly promised to suppress the first alert"
    assert_grep 'Do not declare active implementation or reasoning as a wait' "$brief" \
      "$kind brief did not limit the declaration to actual waits"
  done
  pass "fm-brief.sh: ship and scout scaffolds declare a validation-round pause once, then hold it"
}

# A scout brief offers the Lavish review loop for every compatible board version,
# including older builds that use the legacy reply path.
test_scout_lavish_line_follows_presentation_floor() {
  local base label version expect case_dir fakebin brief n=0
  local hosting='use the lavish-axi rule'
  local text_only='deliver your findings as a text report without Lavish'
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  while IFS='^' read -r label version expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/scout-lavish-$n"
    mkdir -p "$case_dir/home/data"
    fakebin=$(fm_fakebin "$case_dir")
    [ "$version" = absent ] || fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION "$version"
    PATH="$fakebin:$base" FM_HOME="$case_dir/home" \
      "$ROOT/bin/fm-brief.sh" scout-lavish alpha --scout >/dev/null \
      || fail "$label: scout scaffold failed"
    brief="$case_dir/home/data/scout-lavish/brief.md"
    if [ "$expect" = hosting ]; then
      assert_grep "$hosting" "$brief" "$label: scout brief did not offer the Lavish review loop"
      assert_no_grep "$text_only" "$brief" "$label: scout brief withheld Lavish from a compatible build"
    else
      assert_grep "$text_only" "$brief" "$label: scout brief did not ask for a text report"
      assert_no_grep "$hosting" "$brief" "$label: scout brief offered a below-floor Lavish"
    fi
  done <<'ROWS'
lavish-axi at the board compatibility floor^0.1.77^hosting
lavish-axi below the reply feature floor^0.1.79^hosting
lavish-axi at the reply feature floor^0.1.80^hosting
lavish-axi above the reply feature floor^0.2.0^hosting
lavish-axi below the board compatibility floor^0.1.76^text
absent lavish-axi^absent^text
ROWS
  pass "fm-brief.sh: scout Lavish hosting follows the bootstrap lavish-axi floor"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"
  assert_grep "## Captain's intent" "$brief" "scout brief missing Captain's intent subsection"
  assert_grep "## Firstmate spec" "$brief" "scout brief missing Firstmate spec subsection"
  assert_grep "{FIRSTMATE_SPEC}" "$brief" "scout brief missing the spec placeholder"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  assert_no_grep "## Captain's intent" "$brief" \
    "secondmate charter must not grow ship/scout Task subsections"
  assert_no_grep "{FIRSTMATE_SPEC}" "$brief" \
    "secondmate charter must not carry the Firstmate spec placeholder"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}

# Every ship and scout brief ends its delivery contract with the task Definition
# Of Done section, which names the task contract on its contract= line; the
# scaffold leaves a template there, unreviewed, for the define-done-and-grading
# skill to replace, and never overwrites a contract already written. A
# secondmate charter carries neither.
test_ship_and_scout_briefs_carry_the_task_dod_and_grading_sections() {
  local home id brief contract delivery task
  home="$TMP_ROOT/dod-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-ship-nm some-proj --mode no-mistakes >/dev/null 2>&1 || fail "ship scaffold failed"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-ship-dp some-proj --mode direct-PR >/dev/null 2>&1 || fail "direct-PR scaffold failed"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-ship-lo some-proj --mode local-only >/dev/null 2>&1 || fail "local-only scaffold failed"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-scout some-proj --scout >/dev/null 2>&1 || fail "scout scaffold failed"
  for id in dod-ship-nm dod-ship-dp dod-ship-lo dod-scout; do
    brief="$home/data/$id/brief.md"
    contract="$home/data/$id/contract.md"
    grep -qxF "## Definition Of Done (task)" "$brief" || fail "$id: brief missing the task Definition of Done section"
    grep -qxF "contract=$contract" "$brief" || fail "$id: brief does not name its contract by absolute path"
    for heading in '## Definition Of Done' "## How You're Graded" '## Contract Review'; do
      grep -qxF "$heading" "$contract" || fail "$id: contract template missing $heading"
    done
    assert_grep '- Exit and basis: pending' "$contract" "$id: the contract template does not start unreviewed"
    assert_grep 'define-done-and-grading' "$contract" "$id: the contract template does not name the skill that writes it"
    assert_no_grep 'PR size budget' "$brief" "$id: brief must not carry a retired PR size budget"
    delivery=$(grep -nxF '# Definition of done' "$brief" | head -n 1 | cut -d: -f1)
    task=$(grep -nxF '## Definition Of Done (task)' "$brief" | head -n 1 | cut -d: -f1)
    [ -n "$delivery" ] && [ -n "$task" ] && [ "$delivery" -lt "$task" ] \
      || fail "$id: the task section must follow the delivery-contract Definition of done (lines: $delivery $task)"
  done
  mkdir -p "$home/data/dod-written"
  printf 'adopted\n' > "$home/data/dod-written/contract.md"
  printf 'adopted\n' > "$home/adopted.expected"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-written some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "scaffolding beside a written contract failed"
  cmp -s "$home/adopted.expected" "$home/data/dod-written/contract.md" || fail "scaffolding overwrote a written contract"
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" dod-sm --secondmate alpha >/dev/null 2>&1 || fail "charter scaffold failed"
  assert_no_grep "Definition Of Done (task)" "$home/data/dod-sm/brief.md" "secondmate charter must not carry the task Definition of Done"
  [ ! -e "$home/data/dod-sm/contract.md" ] || fail "secondmate charter scaffold wrote a contract"
  pass "fm-brief: ship and scout briefs name a task contract and scaffold its template, charters do not"
}

# Contract: a waiting worker spends no turns. A decision wait ends the turn, an
# external wait sleeps in one blocking shell command, a background long command
# is reattached rather than stopped, and a waiting worker neither polls its inbox
# nor polls a pipeline between holds.
test_workers_wait_without_spending_turns() {
  local home id brief
  home="$TMP_ROOT/wait-home"
  mkdir -p "$home/data" "$home/config"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-ship some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-scout some-proj --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  for id in brief-wait-ship brief-wait-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "end your turn at once" "$brief" "$id: a decision wait must end the turn"
    assert_grep "with ONE blocking shell command that returns when the state changes" "$brief" \
      "$id: an external wait must sleep in one blocking shell command"
    assert_grep "gh pr checks <pr> --watch" "$brief" "$id: the CI wait primitive is missing"
    assert_grep "until <condition>; do sleep 30; done" "$brief" "$id: the slot wait primitive is missing"
    assert_grep "a \`timeout\` of at most 2700 seconds" "$brief" "$id: the Pi ceiling is missing"
    assert_grep "its maximum \`timeout\` of 600000 ms" "$brief" "$id: the Claude Code ceiling is missing"
    assert_grep "empty \`write_stdin\` polls of up to 300000 ms" "$brief" "$id: the Codex ceiling is missing"
    assert_grep "records its own timeout automatically, so never record it again by hand" "$brief" \
      "$id: a helper-run timeout must not be recorded a second time by hand"
    assert_grep "is the sanctioned foreground wait" "$brief" \
      "$id: the wait a Claude Code worker may use is not named"
    assert_grep "the still-running job has not failed: reattach to it, never stop because of it" "$brief" \
      "$id: an elapsed wait bound must not stop a background long command"
    assert_grep "reattach with \`no-mistakes axi run --wait\` instead, and never send the same \`respond\` again" "$brief" \
      "$id: a timed-out respond must reattach with axi run, never resend its answer"
    assert_grep "Do not poll or list the inbox while waiting; a waiting instruction rings." "$brief" \
      "$id: polling the inbox while waiting is not forbidden"
    assert_grep "natural checkpoint" "$brief" "$id: the flag dropped the natural-checkpoint inbox check"
  done
  brief="$home/data/brief-wait-ship/brief.md"
  assert_no_grep "background the drive call" "$brief" "the brief must not background a drive call"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-sm --secondmate --no-projects >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$home/data/brief-wait-sm/brief.md"
  assert_grep "Do not poll or list the inbox while waiting; a waiting instruction rings." "$brief" \
    "secondmate: polling the inbox while waiting is not forbidden"
  assert_grep "natural checkpoint" "$brief" "secondmate: the flag dropped the natural-checkpoint inbox check"
  pass "fm-brief: workers end the turn on a decision, wait in one blocking shell command, and never poll"
}

# With config/wait-no-turns-off the scaffold keeps the pre-flag brief and drive text.
test_wait_no_turns_absent_keeps_the_previous_brief() {
  local home brief
  home="$TMP_ROOT/wait-off"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns-off"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-off some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  brief="$home/data/brief-wait-off/brief.md"
  assert_no_grep "end your turn at once" "$brief" "the opt-out still added the waiting section"
  assert_grep "natural checkpoint" "$brief" "the opt-out dropped the unprompted inbox check"
  assert_no_grep "Do not poll or list the inbox while waiting" "$brief" "the opt-out still added the no-poll inbox line"
  assert_no_grep "issue the same foreground call again" "$brief" \
    "the opt-out still asked for the foreground reattach"
  pass "fm-brief: with config/wait-no-turns-off the brief and drive text stay as they were"
}

test_worker_role_scope() {
  local kind home brief
  home="$TMP_ROOT/worker-role"
  for kind in no-mistakes direct-PR local-only scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --scout >/dev/null || fail "scout scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --mode "$kind" >/dev/null || fail "$kind scaffold failed"
    fi
    brief="$home/data/$kind/brief.md"
    assert_no_grep '# Current worker role contract' "$brief" "$kind scaffolded a second owner of the role scope fm-spawn.sh delivers"
  done
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" supervisor --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed"
  brief="$home/data/supervisor/brief.md"
  assert_no_grep '# Current worker role contract' "$brief" "secondmate received the worker exception"
  assert_no_grep 'do not adopt the supervisor identity' "$brief" "secondmate received the worker exception"
  assert_grep "The local \`AGENTS.md\` is your job description" "$brief" "secondmate lost its supervisor contract"
  assert_grep 'That file is your parent channel' "$brief" "secondmate lost its parent channel"
  pass "fm-brief: scaffolds leave the worker role scope to the launch boundary and keep the secondmate contract"
}

# A home can carry standing worker instructions in its gitignored
# config/brief-include.md. The include must land last on ship and scout
# scaffolds, stay out of charters, change nothing when absent or blank, and stop
# the scaffold before anything is written when the path is unusable.
test_home_brief_include_is_appended_last() {
  local home config brief kind out rc last_heading task_count
  home="$TMP_ROOT/include-home"
  config="$home/config"
  mkdir -p "$config"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-absent some-proj --scout >/dev/null || fail "scout scaffold failed without an include"
  assert_no_grep '# Home brief additions' "$home/data/include-absent/brief.md" "an absent include still added a section"
  printf ' \n\n' > "$config/brief-include.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-blank some-proj --scout >/dev/null || fail "scout scaffold failed with a blank include"
  assert_no_grep '# Home brief additions' "$home/data/include-blank/brief.md" "a blank include still added a section"

  # shellcheck disable=SC2016 # The include is literal text and must never expand at scaffold time.
  printf '%s\n' '# Task' 'Run `house-tool $(id)` first.' > "$config/brief-include.md"
  for kind in ship scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --scout >/dev/null || fail "scout scaffold failed with an include"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --mode no-mistakes >/dev/null || fail "ship scaffold failed with an include"
    fi
    brief="$home/data/include-$kind/brief.md"
    # shellcheck disable=SC2016 # Literal include text.
    assert_grep 'Run `house-tool $(id)` first.' "$brief" "$kind brief did not carry the include verbatim"
    assert_grep 'every other section of this brief takes precedence' "$brief" "$kind include section lost its precedence line"
    last_heading=$(grep -n '^# ' "$brief" | grep -v -x '[0-9]*:# Task' | tail -n 1)
    [ "${last_heading#*:}" = '# Home brief additions' ] \
      || fail "$kind include was not the last generated section (got: $last_heading)"
    task_count=$(sed -n '/^# Home brief additions$/q;p' "$brief" | grep -c -x '# Task')
    [ "$task_count" = 1 ] || fail "$kind scaffold lost its own # Task section ahead of the include"
  done

  printf '%s\n' 'Delivery contract: mode=local-only' > "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-contract some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an include carrying a delivery contract line must stop the scaffold"
  assert_contains "$out" "must not carry a 'Delivery contract: mode=' line" "delivery-contract refusal did not explain itself"
  assert_absent "$home/data/include-contract" "a refused include left a partial scaffold behind"
  printf '%s\n' 'Prefer small commits.' > "$config/brief-include.md"

  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" include-mate --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed with an include"
  assert_no_grep '# Home brief additions' "$home/data/include-mate/brief.md" "a secondmate charter took the brief include"

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$TMP_ROOT/include-empty-config" \
    "$ROOT/bin/fm-brief.sh" include-override some-proj --scout >/dev/null || fail "scout scaffold failed under FM_CONFIG_OVERRIDE"
  assert_no_grep '# Home brief additions' "$home/data/include-override/brief.md" "FM_CONFIG_OVERRIDE did not select the config directory"

  rm -f "$config/brief-include.md"
  mkdir "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-unusable some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an unusable include path must stop the scaffold"
  assert_contains "$out" "brief-include.md must be a readable regular file" "unusable include refusal did not name the file"
  assert_absent "$home/data/include-unusable" "an unusable include left a partial scaffold behind"
  pass "fm-brief.sh: the home brief include lands last on ship and scout, verbatim, and fails closed"
}

# --base-branch names the branch a task starts from and a ship's PR targets. It is
# recorded as a Base branch line under # Setup, which fm-spawn reads back, and is
# refused where no pull request carries the work.
test_base_branch_is_rendered_and_bounded() {
  local home out rc brief base meta_base
  home="$TMP_ROOT/base-branch-home"
  mkdir -p "$home/data"
  # shellcheck source=bin/fm-dod-lib.sh
  . "$ROOT/bin/fm-dod-lib.sh"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-dp-b1 some-proj --mode direct-PR --base-branch feature/hub >/dev/null 2>&1 \
    || fail "direct-PR --base-branch should scaffold"
  brief="$home/data/brief-base-dp-b1/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = feature/hub ] || fail "the direct-PR brief recorded base '$base', not feature/hub"
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  assert_grep 'open a PR with `gh-axi` that is ready for review, not a draft, against the base branch `feature/hub` (`--base feature/hub`)' "$brief" \
    "the direct-PR definition of done does not target the base branch"
  # shellcheck disable=SC2016
  assert_grep 'Never push to the base branch `feature/hub` or the default branch' "$brief" \
    "the direct-PR safety rule does not protect the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-nm-b2 some-proj --mode no-mistakes --base-branch release/1.2 >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch should scaffold"
  brief="$home/data/brief-base-nm-b2/brief.md"
  # shellcheck disable=SC2016
  assert_grep '(`--base release/1.2`)' "$brief" \
    "the collapsed direct-PR definition of done does not pass the base branch"

  # A base git accepts but the shell would expand is quoted in worker commands.
  # shellcheck disable=SC2016  # the literal $HOTFIX is the point
  meta_base='release/$HOTFIX'
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b8 some-proj --mode no-mistakes --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch with a shell metacharacter should scaffold"
  brief="$home/data/brief-base-meta-b8/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = "$meta_base" ] || fail "the brief recorded base '$base', not $meta_base"
  # shellcheck disable=SC2016
  assert_grep '(`--base release/\$HOTFIX`)' "$brief" \
    "the collapsed direct-PR command did not shell-quote the base branch"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b9 some-proj --mode direct-PR --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "direct-PR --base-branch with a shell metacharacter should scaffold"
  # shellcheck disable=SC2016
  assert_grep '(`--base release/\$HOTFIX`)' "$home/data/brief-base-meta-b9/brief.md" \
    "the direct-PR command did not shell-quote the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-scout-b3 some-proj --scout --base-branch feature/hub >/dev/null 2>&1 \
    || fail "scout --base-branch should scaffold"
  base=$(fm_brief_base_branches "$home/data/brief-base-scout-b3/brief.md")
  [ "$base" = feature/hub ] || fail "the scout brief recorded base '$base', not feature/hub"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-none-b4 some-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/brief-base-none-b4/brief.md"
  ! fm_brief_base_branches "$brief" >/dev/null || fail "a brief without --base-branch recorded a base"
  assert_grep 'at a detached HEAD on a clean default branch.' "$brief" \
    "a brief without --base-branch changed its default-branch setup line"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-lo-b5 some-proj --mode local-only --base-branch feature/hub 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "local-only --base-branch should be refused"
  assert_contains "$out" "mode=local-only" "the local-only refusal did not explain itself"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-bad-b6 some-proj --mode direct-PR --base-branch 'bad..name' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid base branch name should be refused"
  out=$(FM_HOME="$home" FM_SECONDMATE_CHARTER=charter "$ROOT/bin/fm-brief.sh" brief-base-sm-b7 --secondmate --no-projects --base-branch feature/hub 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate charter should refuse --base-branch"
  for id in brief-base-lo-b5 brief-base-bad-b6 brief-base-sm-b7; do
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused --base-branch scaffold wrote $id"
  done
  pass "fm-brief.sh: --base-branch records the base, targets the PR at it, and is refused where no PR carries it"
}

# (a) An unregistered/default project - no --branch-prefix passed at all - must
# keep every generated ship mode's branch on the legacy "fm/<task-id>" name, byte
# for byte, so every existing firstmate installation is unaffected.
test_ship_branch_prefix_defaults_to_legacy_fm() {
  local home id mode brief
  home="$TMP_ROOT/branch-prefix-default-home"
  mkdir -p "$home/data"
  for id_mode in "brief-branch-nm-e1:no-mistakes" "brief-branch-dp-e2:direct-PR" "brief-branch-lo-e3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    # shellcheck disable=SC2016  # literal backticks around the branch name must stay unexpanded
    assert_grep "\`git checkout -b fm/$id --\`" "$brief" \
      "$mode: omitting --branch-prefix must still create the legacy fm/<task-id> branch"
  done
  pass "fm-brief.sh: --branch-prefix omitted defaults every ship mode to fm/<task-id>"
}

# (b) + (c) A configured override must replace "fm/" everywhere the branch name is
# rendered - the branch-creation command, the never-push rule text, the
# definition-of-done text, and the status-message text - never partially.
test_ship_branch_prefix_override_is_consistent_across_modes() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-override-home"
  mkdir -p "$home/data"

  id="brief-branch-override-nm-e4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "no-mistakes: branch-creation command did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "no-mistakes: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-dp-e5"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "direct-PR: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "push only your \`contrib/$id\` branch" "$brief" \
    "direct-PR: never-push rule text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "direct-PR: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-lo-e6"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "local-only: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "Work only on your \`contrib/$id\` branch" "$brief" \
    "local-only: never-push rule text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "committed on your branch \`contrib/$id\`" "$brief" \
    "local-only: definition-of-done text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "\`done [at=<epoch>]: ready in branch contrib/$id\`" "$brief" \
    "local-only: status-message text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "local-only: brief mixed the legacy fm/ prefix in with the configured override"
  pass "fm-brief.sh: a --branch-prefix override renders identically across every generated section"
}

# An empty override must still resolve to a valid, sensible branch name: the bare
# task id, never a leading slash and never an empty branch name.
test_ship_branch_prefix_empty_override_yields_bare_task_id() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-bare-home"
  mkdir -p "$home/data"
  id="brief-branch-bare-e7"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix '' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b $id --\`" "$brief" \
    "an empty --branch-prefix must yield a bare <task-id> branch"
  assert_no_grep "checkout -b /$id" "$brief" \
    "an empty --branch-prefix produced a leading-slash branch name"
  assert_no_grep "fm/$id" "$brief" \
    "an empty --branch-prefix left the legacy fm/ prefix in place"
  pass "fm-brief.sh: an empty --branch-prefix override resolves to a bare <task-id> branch"
}

test_branch_prefix_is_refused_where_it_does_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/branch-prefix-refused-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
    assert_absent "$home/data/${args%% *}/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
branch-prefix on a scout brief|brief-branchref-f1 some-proj --scout --branch-prefix fix/|--branch-prefix applies only to ship briefs
branch-prefix on a secondmate charter|brief-branchref-f2 --secondmate --no-projects --branch-prefix fix/|--branch-prefix applies only to ship briefs
ROWS
  pass "fm-brief.sh: --branch-prefix is refused on scout and secondmate scaffolds"
}

# A branch prefix is embedded verbatim into a `git checkout -b` command in the
# generated brief, so a space or a leading dash could corrupt or hijack that
# command; both must be rejected loudly rather than silently accepted.
test_branch_prefix_value_is_validated() {
  local home out status
  home="$TMP_ROOT/branch-prefix-validated-home"
  mkdir -p "$home/data"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g1 some-proj --mode no-mistakes --branch-prefix 'bad prefix/' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a space-containing --branch-prefix should be refused"
  assert_contains "$out" "must not contain a space" "space-containing --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g1/brief.md" "refused space-containing --branch-prefix still wrote a brief"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g2 some-proj --mode no-mistakes --branch-prefix=-oops 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a dash-leading --branch-prefix should be refused"
  assert_contains "$out" "must not start with '-'" "dash-leading --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g2/brief.md" "refused dash-leading --branch-prefix still wrote a brief"

  pass "fm-brief.sh: --branch-prefix value is validated against embedded spaces and a leading dash"
}

test_branch_prefix_command_is_shell_safe() {
  local home id prefix marker brief command repo branch
  home="$TMP_ROOT/branch-prefix-shell-safe-home"
  marker="$TMP_ROOT/branch-prefix-shell-safe-marker"
  id='brief-branch-safe-g3'
  prefix="\$(touch\${IFS}$marker)"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix "$prefix" >/dev/null 2>&1 \
    || fail "a ref-format-valid metacharacter prefix should scaffold safely"
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016 # The sed expression intentionally contains literal backticks.
  command=$(sed -n 's/^1\. First action: create your branch: `\(.*\)`$/\1/p' "$brief")
  [ -n "$command" ] || fail "generated brief exposed no branch-creation command"
  repo="$TMP_ROOT/branch-prefix-shell-safe-repo"
  git init -q "$repo" || fail "could not initialize shell-safety fixture repository"
  ( cd "$repo" && eval "$command" ) || fail "generated branch-creation command did not run"
  assert_absent "$marker" "generated branch command executed the prefix's command substitution"
  branch=$(git -C "$repo" branch --show-current)
  [ "$branch" = "$prefix$id" ] \
    || fail "generated branch command did not create the literal configured branch (got '$branch')"
  pass "fm-brief.sh: ref-format-valid shell metacharacters stay literal in generated branch commands"
}

test_worker_role_scope

# Rule 2 governs file edits rather than pool administration, so every crewmate
# scaffold must prohibit the administrative act itself. The rule is emitted from
# one shared string so the ship and scout copies cannot drift apart.
test_crewmate_scaffolds_forbid_pool_administration() {
  local home id brief mode ship_rule scout_rule
  local isolation_rule='The task copy is the isolation: do not create a second worktree inside it; a project flow requiring its own task worktree must create it outside the slot.'
  home="$TMP_ROOT/pool-admin-home"
  mkdir -p "$home/data"

  for mode in no-mistakes direct-PR local-only; do
    id="brief-pool-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "$isolation_rule" "$brief" "$mode ship brief permits a second isolation layer"
    assert_grep "worktree pool" "$brief" \
      "$mode ship brief did not name the shared worktree pool"
    assert_grep "create, remove, return, prune, move, or reassign" "$brief" \
      "$mode ship brief did not state the prohibition around the act"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep 'git worktree add|remove|move|prune' "$brief" \
      "$mode ship brief did not name the concrete git worktree commands"
    assert_grep "treehouse" "$brief" \
      "$mode ship brief did not name the treehouse mutation commands"
    assert_grep "any other worktree provider" "$brief" \
      "$mode ship brief pinned one provider instead of covering every provider"
    assert_grep "sibling slot" "$brief" \
      "$mode ship brief did not forbid writing into a sibling slot"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" \
      "$mode ship brief gave the prohibition no exit for a genuine second-checkout need"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pool-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-pool-scout/brief.md"
  assert_grep "$isolation_rule" "$brief" "scout brief permits a second isolation layer"
  assert_grep "worktree pool" "$brief" "scout brief did not name the shared worktree pool"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" "scout brief gave the prohibition no exit"

  # One shared string, not two copies: the emitted rule must be byte-identical
  # across the ship and scout scaffolds so a later edit cannot fix one and miss
  # the other.
  ship_rule=$(awk '/^7\. Never administer/,/^$/' "$home/data/brief-pool-no-mistakes/brief.md")
  scout_rule=$(awk '/^7\. Never administer/,/^$/' "$brief")
  [ -n "$ship_rule" ] || fail "ship brief emitted no shared-infrastructure rule to compare"
  [ "$ship_rule" = "$scout_rule" ] \
    || fail "ship and scout shared-infrastructure rules have drifted apart"

  # The daemon half of the rule survived the fold.
  assert_grep "no-mistakes" "$brief" "scout brief lost the shared no-mistakes daemon rule"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {the daemon error}' "$brief" \
    "scout brief lost the daemon-error reporting instruction"

  # A secondmate runs its own home and legitimately allocates and returns slots
  # for its own crewmates, so the crewmate prohibition must NOT reach its charter.
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pool-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "create, remove, return, prune, move, or reassign" \
    "$home/data/brief-pool-mate/brief.md" \
    "secondmate charter must not inherit the crewmate pool-administration prohibition"

  pass "fm-brief.sh: every crewmate scaffold forbids administering the shared worktree pool"
}

test_crewmate_scaffolds_require_stopping_private_services() {
  local home mode id brief ship_rule scout_rule verb
  home="$TMP_ROOT/private-service-home"
  mkdir -p "$home/data"

  for verb in paused awaiting; do
  for mode in no-mistakes direct-PR local-only; do
    id="brief-private-$verb-$mode"
    FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB="$verb" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "8. Stop every private service you start." "$brief" \
      "$mode ship brief lacks the private-service rule"
    assert_grep "NO_MISTAKES_HOME" "$brief" \
      "$mode ship brief does not name the private no-mistakes home"
    assert_grep "name it in that status line" "$brief" \
      "$mode ship brief does not require naming the service in the status line"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep 'launchctl bootout gui/$(id -u)/<label>' "$brief" \
      "$mode ship brief does not say how to stop the launchd agent"
    assert_grep "Never use \`no-mistakes daemon stop\` for this" "$brief" \
      "$mode ship brief does not forbid stopping the shared daemon"
    assert_grep "Before you append a \`$verb\`, \`blocked\`, \`needs-decision\`, \`done\`, or \`failed\`" "$brief" \
      "$mode ship private-service rule does not render the configured parking verb"
  done

  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB="$verb" "$ROOT/bin/fm-brief.sh" "brief-private-$verb-scout" alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-private-$verb-scout/brief.md"
  ship_rule=$(awk '/^8\. Stop every private service/,/^$/' "$home/data/brief-private-$verb-no-mistakes/brief.md")
  scout_rule=$(awk '/^8\. Stop every private service/,/^$/' "$brief")
  [ -n "$ship_rule" ] || fail "ship brief emitted no private-service rule to compare"
  [ "$ship_rule" = "$scout_rule" ] || fail "ship and scout private-service rules have drifted apart"
  done

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-private-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "Stop every private service you start." "$home/data/brief-private-mate/brief.md" \
    "secondmate charter must not inherit the crewmate private-service rule"

  pass "fm-brief.sh: ship and scout scaffolds require stopping private services and naming them in the status line"
}

# shellcheck disable=SC2016 # Backticks in the asserted brief text are literal Markdown.
test_ship_scaffolds_teach_the_closes_line() {
  local home mode forge id brief
  home="$TMP_ROOT/closes-line-home"
  mkdir -p "$home/data"

  # A merge through bin/fm-pr-merge.sh closes the items the merged pull request body
  # names (bin/fm-pr-close-items.sh), so every delivery that opens a forge PR teaches the
  # line, with the route that keeps it in the body the merge reads. local-only has no PR
  # body, a Gerrit change has no PR body, and a scout delivers a report.
  for mode in no-mistakes direct-PR; do
    for forge in none forgejo; do
      id="brief-closes-$mode-$forge"
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" --forge "$forge" >/dev/null 2>&1 \
        || fail "fm-brief.sh --mode $mode --forge $forge exited non-zero"
      brief="$home/data/$id/brief.md"
      assert_grep "Closes-backlog-item: $id" "$brief" "$mode/$forge ship brief did not teach the Closes-backlog-item: line with this task's id"
      assert_no_grep 'Closes-backlog-item: <task-id>' "$brief" "$mode/$forge ship brief left the placeholder instead of the task id"
      assert_grep 'in your commit message' "$brief" "$mode/$forge ship brief did not say where the line goes"
      assert_grep 'Train-member: <PR URL>' "$brief" "$mode/$forge ship brief did not teach the Train-member: line for a merge train"
      assert_grep 'closes nothing' "$brief" "$mode/$forge ship brief did not say that only the directive lines close an item"
      assert_grep 'A merge that bin/fm-pr-merge.sh confirms and records itself closes each named item' "$brief" "$mode/$forge ship brief did not say what the line does"
      assert_grep 'fm-pr-close-items-queued-and-polled-merges' "$brief" "$mode/$forge ship brief did not name the queued-merge gap"
      assert_grep 'ead the PR body back' "$brief" "$mode/$forge ship brief did not say to re-check the body"
      assert_grep "then read the body again and confirm each of those lines is there" "$brief" "$mode/$forge ship brief did not say to confirm the re-added lines"
      assert_grep 'any `Train-member:` line for a component that landed' "$brief" "$mode/$forge ship brief did not make the body repair cover the Train-member: lines of a merge train"
      assert_grep "keep every one of them through the pipeline's body rewrite" "$brief" "$mode/$forge ship brief did not say that Train-member: lines must survive the pipeline body rewrite"
      # Main 043: the lines close only inside the one closes block, between its exact marker lines.
      assert_grep '<!-- firstmate-backlog-closes:begin -->' "$brief" "$mode/$forge ship brief did not teach the closes block's begin line"
      assert_grep '<!-- firstmate-backlog-closes:end -->' "$brief" "$mode/$forge ship brief did not teach the closes block's end line"
      assert_grep 'exactly one closes block' "$brief" "$mode/$forge ship brief did not say the body holds exactly one closes block"
      assert_no_grep 'in a paragraph of directive lines alone' "$brief" "$mode/$forge ship brief still teaches the old paragraph rule"
      # Main 045: the block opens the body, in the strict line forms; a quoted copy refuses the body.
      assert_grep "its begin line must be the body's first non-empty line" "$brief" "$mode/$forge ship brief did not say the block opens the body"
      assert_grep 'one space after the colon, nothing after the value, plain printable ASCII' "$brief" "$mode/$forge ship brief did not teach the strict line forms"
      assert_grep 'a second or quoted copy of the block' "$brief" "$mode/$forge ship brief did not say a quoted copy refuses the body"
      assert_grep 'if it is not the first thing in the body' "$brief" "$mode/$forge ship brief's body check does not cover a block that is not first"
      assert_no_grep 'a quoted example closes nothing even with its marker lines' "$brief" "$mode/$forge ship brief still claims a quoted block closes nothing"
      assert_grep 'as the last step before your final done' "$brief" "$mode/$forge ship brief did not order the body check last"
    done
    assert_grep 'gh-axi pr edit <number> --body-file' "$home/data/brief-closes-$mode-none/brief.md" "$mode ship brief did not name the GitHub edit route"
    assert_grep 'tea pulls edit <number>' "$home/data/brief-closes-$mode-forgejo/brief.md" "$mode Forgejo brief did not name the Forgejo edit route"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-closes-local alpha --mode local-only >/dev/null 2>&1 \
    || fail "fm-brief.sh --mode local-only exited non-zero"
  assert_no_grep 'Closes-backlog-item: brief-closes-local' "$home/data/brief-closes-local/brief.md" "the local-only brief taught a Closes-backlog-item: line it has no PR body for"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-closes-gerrit alpha --mode direct-PR --forge gerrit --shape squash >/dev/null 2>&1 \
    || fail "fm-brief.sh --forge gerrit exited non-zero"
  assert_no_grep 'Closes-backlog-item: brief-closes-gerrit' "$home/data/brief-closes-gerrit/brief.md" "the Gerrit brief taught a Closes-backlog-item: line it has no PR body for"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-closes-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  assert_no_grep 'Closes-backlog-item: brief-closes-scout' "$home/data/brief-closes-scout/brief.md" "the scout brief taught the Closes-backlog-item: line"
  pass "fm-brief.sh: every forge-PR delivery teaches the Closes-backlog-item: line and its re-check route; local-only, Gerrit and scout briefs do not"
}

test_crewmate_scaffolds_teach_the_docker_task_marker() {
  local home mode id brief
  home="$TMP_ROOT/docker-marker-home"
  mkdir -p "$home/data"

  # Teardown can remove only the Docker stacks that carry evidence of their task
  # (bin/fm-task-docker-lib.sh), so every worker scaffold must teach the marker
  # that bin/fm-spawn.sh's exported FM_TASK_ID makes free to apply.
  for mode in no-mistakes direct-PR local-only; do
    id="brief-docker-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep '--label fm.task=$FM_TASK_ID' "$brief" "$mode ship brief did not teach the Docker task label"
    assert_grep "bin/fm-stack-start.sh" "$brief" "$mode ship brief did not name the stack-start entry point"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep 'docker compose -p "$FM_TASK_ID"' "$brief" "$mode ship brief did not teach the exact compose project name"
    # shellcheck disable=SC2016
    assert_grep 'fm.task: ${FM_TASK_ID}' "$brief" "$mode ship brief did not teach Compose object labels"
    assert_grep "every declared network and volume" "$brief" "$mode ship brief omitted Compose resource labels"
    assert_grep "valid Compose project name" "$brief" "$mode ship brief omitted the Compose naming constraint"
    assert_grep "starting with a lowercase letter or digit" "$brief" "$mode ship brief omitted the Compose initial-character constraint"
    assert_grep "isolated task-local" "$brief" "$mode ship brief did not isolate Supabase configuration"
    assert_grep 'supabase/config.toml' "$brief" "$mode ship brief did not name the Supabase config"
    assert_grep 'project_id' "$brief" "$mode ship brief did not teach Supabase project configuration"
    assert_grep 'supabase start' "$brief" "$mode ship brief did not teach the supported Supabase command"
    assert_grep "Never edit or start the shared" "$brief" "$mode ship brief did not protect shared Supabase"
    assert_grep 'no task marker, no name starting with your task id (followed by - or _), and no' "$brief" \
      "$mode ship brief did not qualify the absence of task-identifying evidence"
    assert_grep 'Compose project in your worktree cannot be attributed to you and outlives your task' "$brief" \
      "$mode ship brief did not include Compose worktree evidence in the attribution warning"
    assert_no_grep "--project-id" "$brief" "$mode ship brief emitted an unsupported Supabase option"
    # shellcheck disable=SC2016
    assert_no_grep 'starting `$FM_TASK_ID-' "$brief" "$mode ship brief permitted prefixed Compose projects"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-docker-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-docker-scout/brief.md"
  # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
  assert_grep '--label fm.task=$FM_TASK_ID' "$brief" "scout brief did not teach the Docker task label"
  assert_grep "bin/fm-stack-start.sh" "$brief" "scout brief did not name the stack-start entry point"
  # shellcheck disable=SC2016
  assert_grep 'fm.task: ${FM_TASK_ID}' "$brief" "scout brief did not teach Compose object labels"
  # shellcheck disable=SC2016
  assert_grep 'docker compose -p "$FM_TASK_ID"' "$brief" "scout brief did not teach the exact compose project name"
  assert_grep "every declared network and volume" "$brief" "scout brief omitted Compose resource labels"
  assert_grep "valid Compose project name" "$brief" "scout brief omitted the Compose naming constraint"
  assert_grep "starting with a lowercase letter or digit" "$brief" "scout brief omitted the Compose initial-character constraint"
  assert_grep "isolated task-local" "$brief" "scout brief did not isolate Supabase configuration"
  assert_grep 'supabase/config.toml' "$brief" "scout brief did not name the Supabase config"
  assert_grep 'project_id' "$brief" "scout brief did not teach Supabase project configuration"
  assert_grep 'supabase start' "$brief" "scout brief did not teach the supported Supabase command"
  assert_grep "Never edit or start the shared" "$brief" "scout brief did not protect shared Supabase"
  assert_grep 'no task marker, no name starting with your task id (followed by - or _), and no' "$brief" \
    "scout brief did not qualify the absence of task-identifying evidence"
  assert_grep 'Compose project in your worktree cannot be attributed to you and outlives your task' "$brief" \
    "scout brief did not include Compose worktree evidence in the attribution warning"
  assert_no_grep "--project-id" "$brief" "scout brief emitted an unsupported Supabase option"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-docker-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "fm.task" "$home/data/brief-docker-mate/brief.md" \
    "secondmate charter must not inherit the crewmate Docker marker rule"

  pass "fm-brief.sh: every crewmate scaffold teaches the Docker task marker and the secondmate charter does not"
}

# A runaway scratch tree fills the user's whole process table and costs every
# lane its forks (the 2026-10-08 fork-EAGAIN incident), and only the worker's
# own brief reaches an ad-hoc shim, lab, or measurement script. Every crewmate
# scaffold carries the one-line rule that routes such a script through
# bin/fm-proc-budget.sh; the emitted line must be identical for ship and scout.
test_crewmate_scaffolds_route_scratch_scripts_through_the_process_budget() {
  local home="$TMP_ROOT/proc-budget-home" mode brief ship_rule scout_rule
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-budget-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/brief-budget-$mode/brief.md"
    assert_grep "9. Run any shim, lab, or measurement script through" "$brief" \
      "$mode ship brief lacks the process-budget rule"
    assert_grep "$ROOT/bin/fm-proc-budget.sh" "$brief" \
      "$mode ship brief does not name the process-budget wrapper by path"
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-budget-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-budget-scout/brief.md"
  assert_grep "9. Run any shim, lab, or measurement script through" "$brief" \
    "scout brief lacks the process-budget rule"
  ship_rule=$(grep '^9\. Run any shim' "$home/data/brief-budget-no-mistakes/brief.md")
  scout_rule=$(grep '^9\. Run any shim' "$brief")
  [ -n "$ship_rule" ] && [ "$ship_rule" = "$scout_rule" ] \
    || fail "ship and scout process-budget rules have drifted apart"
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-budget-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "fm-proc-budget.sh" "$home/data/brief-budget-mate/brief.md" \
    "a secondmate charter is not a crewmate scratch-script rule"
  pass "fm-brief.sh: every crewmate scaffold routes scratch scripts through the process budget"
}

test_process_budget_command_quotes_foreign_firstmate_path() {
  local home="$TMP_ROOT/budget-foreign-home" mode id brief rule command got
  local foreign_root="$TMP_ROOT/budget helper's root"
  mkdir -p "$home/data" "$foreign_root/bin"
  cp "$ROOT/bin/fm-proc-budget.sh" "$ROOT/bin/fm-proc-info.py" "$foreign_root/bin/"
  for mode in no-mistakes direct-PR local-only scout; do
    id="brief-budget-foreign-$mode"
    if [ "$mode" = scout ]; then
      FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout >/dev/null 2>&1 \
        || fail "foreign-root scout brief failed"
    else
      FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --mode "$mode" >/dev/null 2>&1 \
        || fail "foreign-root $mode brief failed"
    fi
    brief="$home/data/$id/brief.md"
    rule=$(grep '^9\. Run any shim' "$brief")
    command=${rule#*\`}
    command=${command%%\`*}
    command=${command% -- <command...>}
    got=$(bash -c "$command -- printf '%s' 'budget command executed'") \
      || fail "the emitted $mode budget command could not execute from a quoted root"
    assert_equals "budget command executed" "$got" "the emitted $mode command must execute the wrapper"
  done
  pass "fm-brief.sh: emitted process-budget commands execute from foreign paths"
}

# A first lane must never be told to create the nested worktree that leaked
# under pool slots, and must never be left with a wait and no route. The ship
# brief is the generated text a lane reads: it forbids the second tree and, for
# a manifest or second-worktree demand, tells the lane to stop with one blocked
# line naming the single firstmate question and the slot-manifest key.
test_ship_brief_does_not_instruct_a_nested_worktree() {
  local home id brief mode
  home="$TMP_ROOT/slot-provisioning-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="brief-slot-provisioning-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh failed to scaffold the $mode slot-provisioning brief"
    brief="$home/data/$id/brief.md"
    assert_grep 'Do not create a second tree with' "$brief" \
      "the $mode ship brief does not forbid the nested worktree"
    assert_grep 'from inside this slot; that nested worktree has no owner.' "$brief" \
      "the $mode ship brief does not say the nested worktree has no owner"
    if grep -F 'provision_existing_slot' "$brief" >/dev/null; then
      fail "the $mode ship brief still sends the lane to Vernant's create-only slot provisioner"
    fi
    if grep -F 'worktree-python-environments.md' "$brief" >/dev/null; then
      fail "the $mode ship brief still points at the slot-provisioning doc"
    fi
    assert_grep 'do not create a second tree and do not wait without a route. Append exactly one blocked line:' "$brief" \
      "the $mode ship brief lost its no-wait route line for a manifest or second-worktree demand"
    assert_grep 'blocked [at=<epoch>] [key=slot-manifest]: firstmate, which route should this slot use - run the existing-slot provisioner, retire or replace the manifest, or accept the existing one?' "$brief" \
      "the $mode ship brief lost its keyed firstmate route line"
    if grep -qw 'Main' "$brief"; then
      fail "the $mode ship brief says Main instead of firstmate"
    fi
    if grep -F 'start_task_worktree.py' "$brief" | grep -vF -e 'Do not create' -e 'Never run' >/dev/null; then
      fail "the $mode ship brief mentions start_task_worktree.py outside a prohibition"
    fi
    # shellcheck disable=SC2016  # literal backticks around the branch name must stay unexpanded
    assert_grep "\`git checkout -b fm/$id --\`" "$brief" \
      "the $mode ship brief lost its branch step"
  done
  pass "fm-brief.sh: a ship brief forbids the nested worktree and gives the lane a blocked route"
}

# The dispatch refusal is one refusal, not one per round trip: a scaffolded ship
# brief with both Task bodies and its contract template
# still unfilled names every problem in a single pass and ends with the
# runnable repairs naming the brief and the contract to write.
test_spawn_lists_every_dispatch_placeholder_in_one_refusal() {
  local home proj fakebin id out status
  home="$TMP_ROOT/dispatch-refusal/home"
  proj="$TMP_ROOT/dispatch-refusal/project"
  fakebin="$TMP_ROOT/dispatch-refusal/bin"
  id="dispatch-refusal-wp1"
  mkdir -p "$home/state" "$home/config" "$home/projects" "$fakebin"
  fm_git_init_commit "$proj"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" project --mode no-mistakes >/dev/null 2>&1 \
    || fail "the ship brief did not scaffold"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux \
    PATH="$fakebin:$PATH" "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude \
    --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "a half-filled brief must still refuse to spawn: $out"
  [ "$(printf '%s\n' "$out" | grep -c 'is listed once:$')" -eq 1 ] \
    || fail "a half-filled brief produced more than one refusal: $out"
  assert_contains "$out" "  ## Captain's intent still holds {TASK}" "the refusal omitted the intent problem"
  assert_contains "$out" "  ## Firstmate spec still holds {FIRSTMATE_SPEC}" "the refusal omitted the spec problem"
  assert_contains "$out" "contract $home/data/$id/contract.md: its Exit is pending" "the refusal omitted the unreviewed contract"
  assert_contains "$out" "write the task contract with the define-done-and-grading skill" "the refusal omitted the contract repair"
  [ ! -e "$home/state/$id.meta" ] || fail "a refused spawn left a task record"
  pass "fm-spawn: a half-filled brief produces one refusal naming every problem and its repair"
}

# The worktree-isolation refusal keeps its resolved paths and now carries the
# relaunch command and the reassociation alternative. The function runs against
# a stubbed isolation predicate so the exact refusal text is what is judged.
test_worktree_isolation_refusal_carries_the_repair() {
  # shellcheck disable=SC2034 # SCRIPT_DIR is consumed by the eval'd validate_spawn_worktree body.
  local source out status SCRIPT_DIR="$ROOT/bin"
  source=$(sed -n '/^validate_spawn_worktree() {/,/^}/p' "$ROOT/bin/fm-spawn.sh")
  [ -n "$source" ] || fail "could not read validate_spawn_worktree from bin/fm-spawn.sh"
  out=$(
    exec 2>&1
    # shellcheck disable=SC2034 # consumed by the eval'd validate_spawn_worktree body.
    WT="$TMP_ROOT/primary-checkout"
    # shellcheck disable=SC2034 # consumed by the eval'd validate_spawn_worktree body.
    PROJ_ABS="$TMP_ROOT/project-clone"
    # shellcheck disable=SC2034 # consumed by the eval'd validate_spawn_worktree body.
    FM_TASK_COPY_TOP="$TMP_ROOT/project-clone"
    # shellcheck disable=SC2329 # The eval'd validate_spawn_worktree calls this fixture predicate.
    fm_task_copy_isolated() { return 1; }
    eval "$source"
    validate_spawn_worktree "treehouse get" "tmux pane"
  )
  status=$?
  expect_code 1 "$status" "the worktree isolation guard must still refuse"
  assert_contains "$out" "treehouse get did not yield an isolated worktree" "the refusal lost its resolved source"
  assert_contains "$out" "resolved '$TMP_ROOT/primary-checkout'" "the refusal lost the resolved path"
  assert_contains "$out" "spawning project '$TMP_ROOT/project-clone'" "the refusal lost the spawning project"
  assert_contains "$out" "refusing to launch to avoid tangling the primary checkout" "the refusal lost its decision"
  assert_contains "$out" "error: repair: relaunch with the registered project clone and its exact flags: bin/fm-spawn.sh <task> <project-clone> --mode <mode> --yolo <on|off>; for an existing task, re-point its record at the replacement copy instead: bin/fm-control.sh <task> reassociate --worktree <replacement-copy>" \
    "the isolation refusal did not print the runnable repair"
  pass "fm-spawn: the worktree-isolation refusal prints the relaunch and reassociation repair"
}

# The backend-capability refusal names the spawn-capable backends the code
# accepts and the invocation that selects one.
test_spawn_backend_refusal_names_spawn_capable_backends_and_invocation() {
  local home proj fakebin id out status
  home="$TMP_ROOT/backend-refusal/home"
  proj="$TMP_ROOT/backend-refusal/project"
  fakebin="$TMP_ROOT/backend-refusal/bin"
  id="backend-refusal-wp1"
  mkdir -p "$home/data/$id" "$home/state" "$home/config" "$home/projects" "$fakebin"
  fm_git_init_commit "$proj"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux \
    PATH="$fakebin:$PATH" "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude \
    --mode no-mistakes --yolo off --backend bogus 2>&1)
  status=$?
  expect_code 1 "$status" "an unknown backend must still refuse: $out"
  assert_contains "$out" "unknown backend 'bogus' (known: tmux herdr zellij orca cmux)" \
    "the refusal did not name the known backends"
  assert_contains "$out" "spawn-capable: tmux herdr zellij orca cmux" \
    "the refusal did not name the spawn-capable backends"
  assert_contains "$out" "error: repair: relaunch on a spawn-capable backend" \
    "the refusal did not print the repair"
  assert_contains "$out" "bin/fm-spawn.sh <task> <project> --mode <mode> --yolo <on|off> --backend <name>" \
    "the refusal did not print the working invocation"
  pass "fm-spawn: the backend refusal names the spawn-capable backends and the invocation"
}

# The allowlist-listed API-billing refusal prints the exact env-u relaunch and
# the deliberate --allow-api-key alternative.
test_api_key_refusal_carries_the_billing_repair() {
  local out status
  out=$(
    exec 2>&1
    # shellcheck source=bin/fm-api-key-guard-lib.sh
    . "$ROOT/bin/fm-api-key-guard-lib.sh"
    ANTHROPIC_API_KEY=sk-ant-test-key fm_api_key_guard claude 0 '' 1 ANTHROPIC_API_KEY ''
  )
  status=$?
  expect_code 1 "$status" "the API-key guard must still refuse an allowlist-listed key"
  assert_contains "$out" "ANTHROPIC_API_KEY is set and would reach the claude worker through config/launch-env-allowlist" \
    "the refusal lost its fault and route"
  assert_contains "$out" "repair: env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN bin/fm-spawn.sh <task> <project> --mode <mode> --yolo <on|off>" \
    "the refusal did not print the env-u relaunch"
  assert_contains "$out" "or pass --allow-api-key to deliberately bill the API" \
    "the refusal did not print the deliberate alternative"
  pass "the API-key guard refusal prints the env-u relaunch and the deliberate opt-in"
}

test_script_parses
test_no_heredoc_in_command_substitution
test_help_includes_entire_header
test_ship_modes_generate_clean_briefs
test_reconciled_source_token
test_forge_selection_renders_correct_cli
test_ship_mode_is_required_and_closed_set
test_crewmate_scaffolds_route_scratch_scripts_through_the_process_budget
test_process_budget_command_quotes_foreign_firstmate_path
test_ship_brief_does_not_instruct_a_nested_worktree
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_faster_paths_use_configured_authority_without_stacked_review
test_no_mistakes_dod_wording
test_no_mistakes_dod_green_detection
test_pr_based_dod_requires_non_draft
test_ask_user_escalation_format
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_documented_global_replace_leaves_the_herdr_gate_intact
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_secondmate_marked_request_reporting_contract
test_secondmate_directory_paths_are_absolute_and_output_is_stable
test_pause_verb_override_renders_all_brief_scaffolds
test_ship_and_scout_teach_validation_round_pause
test_scout_and_secondmate_scaffold
test_ship_and_scout_briefs_carry_the_task_dod_and_grading_sections
test_spawn_lists_every_dispatch_placeholder_in_one_refusal
test_worktree_isolation_refusal_carries_the_repair
test_spawn_backend_refusal_names_spawn_capable_backends_and_invocation
test_api_key_refusal_carries_the_billing_repair
test_scout_lavish_line_follows_presentation_floor
test_workers_wait_without_spending_turns
test_wait_no_turns_absent_keeps_the_previous_brief
test_home_brief_include_is_appended_last
test_base_branch_is_rendered_and_bounded
test_ship_branch_prefix_defaults_to_legacy_fm
test_ship_branch_prefix_override_is_consistent_across_modes
test_ship_branch_prefix_empty_override_yields_bare_task_id
test_branch_prefix_is_refused_where_it_does_not_apply
test_branch_prefix_value_is_validated
test_branch_prefix_command_is_shell_safe
test_crewmate_scaffolds_forbid_pool_administration
test_crewmate_scaffolds_require_stopping_private_services
test_crewmate_scaffolds_teach_the_docker_task_marker
test_ship_scaffolds_teach_the_closes_line
