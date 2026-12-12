#!/usr/bin/env bash
# Contract tests for .github/workflows/ci.yml's runner-spend safeguards.
#
# Origin: the 2026-09-12 GitHub Actions starvation incident. firstmate CI had no
# concurrency deduplication, so every superseded PR head kept its full job
# fan-out, and four jobs carried no timeout at all. These tests hold both
# safeguards: PR runs supersede within one PR, main pushes coalesce into one
# running plus one pending run per branch without ever cancelling the running
# one, and every CI job carries a finite hang tripwire drawn from the
# four-tier timeout policy that docs/fm-test-portable-shards.md "Timeouts"
# owns (fast, normal, heavy, watcher), so no job drifts back to a one-off number.
#
# The workflow is parsed as YAML and its concurrency expressions are resolved
# against simulated pull_request and push contexts, so the assertions describe
# what GitHub would do, not how the file happens to be spelled.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-tools-lib.sh
. "$ROOT/bin/fm-tools-lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"
PR_GATE_WORKFLOW="${FM_PR_GATE_WORKFLOW:-$ROOT/.github/workflows/pr-gate.yml}"

assert_present "$CI_WORKFLOW" ".github/workflows/ci.yml is missing"
assert_present "$PR_GATE_WORKFLOW" ".github/workflows/pr-gate.yml is missing"
command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .github/workflows/ci.yml as YAML"

# Resolve the workflow's concurrency contract under one simulated event and
# print "<group><TAB><cancel-in-progress>". Evaluates GitHub Actions
# expressions (||, &&, ==, !=, parentheses, format(...), context references).
resolve_concurrency() {
  local event=$1 pr_number=$2 run_id=$3 ref=${4:-refs/heads/main}
  ruby -ryaml -e '
doc = YAML.load_file(ARGV[0])
concurrency = doc.fetch("concurrency")
context = {
  "github.workflow" => doc.fetch("name"),
  "github.event_name" => ARGV[1],
  "github.event.pull_request.number" => ARGV[2],
  "github.run_id" => ARGV[3],
  "github.ref" => ARGV[4],
}

truthy = lambda { |v| !(v.nil? || v == false || v == "" || v == 0) }

parse_expr = nil
tokenize = lambda do |src|
  tokens = []
  i = 0
  while i < src.length
    case src[i]
    when /\s/
      i += 1
    when "(", ")", ","
      tokens << src[i]
      i += 1
    when "\x27"
      j = i + 1
      j += 1 while j < src.length && src[j] != "\x27"
      raise "unterminated string in #{src.inspect}" if j >= src.length
      tokens << [:str, src[(i + 1)...j]]
      i = j + 1
    else
      if src[i, 2] == "&&" || src[i, 2] == "||" || src[i, 2] == "==" || src[i, 2] == "!="
        tokens << src[i, 2]
        i += 2
      elsif (m = src[i..].match(/\A[A-Za-z_][A-Za-z0-9_.]*/))
        tokens << [:ident, m[0]]
        i += m[0].length
      else
        raise "unexpected char at #{src[i..].inspect}"
      end
    end
  end
  tokens
end

eval_tokens = lambda do |tokens|
  pos = 0
  peek = -> { tokens[pos] }
  consume = -> { t = tokens[pos]; pos += 1; t }

  parse_primary = lambda do
    t = peek.call
    if t == "("
      consume.call
      val = parse_expr.call
      raise "expected )" unless consume.call == ")"
      val
    elsif t.is_a?(Array) && t[0] == :str
      consume.call
      t[1]
    elsif t.is_a?(Array) && t[0] == :ident
      name = consume.call[1]
      if peek.call == "("
        consume.call
        args = []
        unless peek.call == ")"
          loop do
            args << parse_expr.call
            break unless peek.call == ","
            consume.call
          end
        end
        raise "expected )" unless consume.call == ")"
        raise "unsupported function #{name}" unless name == "format"
        args[0].to_s.gsub(/\{(\d+)\}/) { args.fetch(Regexp.last_match(1).to_i + 1).to_s }
      else
        raise "unresolvable context reference: #{name}" unless context.key?(name)
        context.fetch(name)
      end
    else
      raise "unexpected token #{t.inspect}"
    end
  end

  parse_eq = lambda do
    left = parse_primary.call
    while peek.call == "==" || peek.call == "!="
      op = consume.call
      right = parse_primary.call
      left = op == "==" ? (left.to_s == right.to_s) : (left.to_s != right.to_s)
    end
    left
  end

  parse_and = lambda do
    left = parse_eq.call
    while peek.call == "&&"
      consume.call
      right = parse_eq.call
      left = truthy.call(left) ? right : false
    end
    left
  end

  parse_expr = lambda do
    left = parse_and.call
    while peek.call == "||"
      consume.call
      right = parse_and.call
      left = truthy.call(left) ? left : right
    end
    left
  end

  res = parse_expr.call
  raise "trailing tokens: #{tokens[pos..].inspect}" if pos < tokens.length
  res
end

interpolate = lambda do |raw|
  return raw.to_s if raw == true || raw == false
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/) { eval_tokens.call(tokenize.call(Regexp.last_match(1))).to_s }
end

puts [interpolate.call(concurrency.fetch("group")),
      interpolate.call(concurrency.fetch("cancel-in-progress"))].join("\t")
' "$CI_WORKFLOW" "$event" "$pr_number" "$run_id" "$ref"
}

job_timeout() {
  ruby -ryaml -e '
puts YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$1"
}

# Tier membership is the executable inventory of the timeout policy: a new job
# must join a tier, and a job-level value outside these tiers is exactly the
# one-off number the policy removed.
FAST_TIER_JOBS='pr-plan ci-gate test-coverage invariants tests-timing-aggregate tool-assets'
NORMAL_TIER_JOBS='lint-pr tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-parallel-3 tests-portable-family-parallel tests-portable-serial macos-stock-bash'
HEAVY_TIER_JOBS='tests-herdr full-matrix'
# The PR cancel job's own tier: an outer cap above every other job's timeout.
WATCHER_TIER_JOBS='cancel-on-failure'

# Print the one timeout every listed job shares; fail on any disagreement.
tier_timeout() {  # <tier> <job>...
  local tier=$1 job first actual
  shift
  first=
  for job in "$@"; do
    actual=$(job_timeout "$job") || fail "could not read the $job timeout"
    case "$actual" in ''|*[!0-9]*) fail "$job ($tier tier) has no integer timeout, got $actual" ;; esac
    if [ -z "$first" ]; then
      first=$actual
    elif [ "$actual" != "$first" ]; then
      fail "$tier tier jobs must share one timeout, got $first and $actual ($job)"
    fi
  done
  printf '%s\n' "$first"
}

# Print every job id in the workflow, one per line.
workflow_jobs() {
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").keys' "$CI_WORKFLOW"
}

group_of() { printf '%s\n' "$1" | cut -f1; }
cancel_of() { printf '%s\n' "$1" | cut -f2; }

test_pr_pushes_supersede_within_one_pr() {
  local first second
  first=$(resolve_concurrency pull_request 108 900001) || fail "could not resolve PR concurrency"
  second=$(resolve_concurrency pull_request 108 900002) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "two runs of one PR must share a concurrency group, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "PR runs must cancel the in-progress run, got $(cancel_of "$first")"
  pass "a newer push to one PR supersedes that PR's in-flight CI"
}

test_separate_prs_do_not_cancel_each_other() {
  local one two
  one=$(resolve_concurrency pull_request 108 900001) || fail "could not resolve PR concurrency"
  two=$(resolve_concurrency pull_request 109 900003) || fail "could not resolve PR concurrency"
  [ "$(group_of "$one")" != "$(group_of "$two")" ] \
    || fail "distinct PRs must not share a concurrency group ($(group_of "$one"))"
  pass "distinct PRs get distinct concurrency groups"
}

test_main_pushes_coalesce_to_single_live_run() {
  local first second dispatch pr other_branch other_dispatch
  first=$(resolve_concurrency push '' 900010 refs/heads/main) || fail "could not resolve main push concurrency"
  second=$(resolve_concurrency push '' 900011 refs/heads/main) || fail "could not resolve main push concurrency"
  dispatch=$(resolve_concurrency workflow_dispatch '' 900014 refs/heads/main) || fail "could not resolve main workflow_dispatch concurrency"
  [ "$(group_of "$first")" = "ci-main-full" ] \
    || fail "main pushes must use ci-main-full concurrency group, got $(group_of "$first")"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "every push to main must share ci-main-full, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "main pushes must coalesce with cancel-in-progress: true so at most 1 live main run runs at once, got $(cancel_of "$first")"
  [ "$(group_of "$dispatch")" = "ci-main-full" ] \
    || fail "workflow_dispatch on main must share ci-main-full with push: main, got $(group_of "$dispatch")"
  [ "$(cancel_of "$dispatch")" = true ] \
    || fail "workflow_dispatch on main must set cancel-in-progress: true, got $(cancel_of "$dispatch")"
  pr=$(resolve_concurrency pull_request 108 900012) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" != "$(group_of "$pr")" ] \
    || fail "a main push must not share a group with a pull request run ($(group_of "$pr"))"
  other_branch=$(resolve_concurrency push '' 900013 refs/heads/release) || fail "could not resolve release push concurrency"
  [ "$(group_of "$first")" != "$(group_of "$other_branch")" ] \
    || fail "pushes to non-main branches must not share ci-main-full ($(group_of "$other_branch"))"
  [ "$(cancel_of "$other_branch")" = false ] \
    || fail "pushes to non-main branches must keep cancel-in-progress: false, got $(cancel_of "$other_branch")"
  other_dispatch=$(resolve_concurrency workflow_dispatch '' 900015 refs/heads/release) || fail "could not resolve release workflow_dispatch concurrency"
  [ "$(group_of "$first")" != "$(group_of "$other_dispatch")" ] \
    || fail "workflow_dispatch on non-main branches must not share ci-main-full ($(group_of "$other_dispatch"))"
  [ "$(cancel_of "$other_dispatch")" = false ] \
    || fail "workflow_dispatch on non-main branches must keep cancel-in-progress: false, got $(cancel_of "$other_dispatch")"
  pass "main pushes and workflow_dispatch on main coalesce onto ci-main-full with cancel-in-progress: true while non-main pushes and dispatches stay isolated"
}

test_main_push_respects_24_slot_cap() {
  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "main 24-slot cap contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
fm = jobs.fetch("full-matrix")
max_p = fm.fetch("strategy").fetch("max-parallel")
raise "full-matrix max-parallel must be an integer <= 24, got #{max_p.inspect}" unless max_p.is_a?(Integer) && max_p >= 1 && max_p <= 24
needs = Array(fm.fetch("needs"))
%w[pr-plan test-coverage invariants].each do |fast_job|
  raise "full-matrix must wait for #{fast_job} so its slot finishes before full-matrix runs" unless needs.include?(fast_job)
end
# On push: main (run_full == true), no other Linux job may run concurrently with full-matrix.
# tool-assets and cancel-on-failure are gated to pull_request events only.
concurrent_linux = jobs.select do |name, job|
  next false if %w[pr-plan test-coverage invariants full-matrix macos-stock-bash tests-timing-aggregate cancel-on-failure tool-assets ci-gate].include?(name)
  true
end
concurrent_linux.each do |name, job|
  cond = job["if"].to_s
  raise "#{name} could run concurrently with full-matrix unless gated by run_full != 'true' or pull_request-only: #{cond.inspect}" \
    unless cond.include?("needs.pr-plan.outputs.run_full != 'true'") || cond.include?("github.event_name == 'pull_request'")
end
RUBY
  pass "full-matrix caps concurrent main Linux slots at <= 24 and gates out separate PR lane jobs"
}

test_every_job_has_a_finite_timeout() {
  local reported
  reported=$(ruby -ryaml -e '
YAML.load_file(ARGV[0]).fetch("jobs").each do |name, job|
  timeout = job["timeout-minutes"]
  next if timeout.is_a?(Integer) && timeout > 0
  puts "#{name}: #{timeout.inspect}"
end
' "$CI_WORKFLOW") || fail "could not read job timeouts from ci.yml"
  [ -z "$reported" ] || fail "these CI jobs have no finite hang tripwire:"$'\n'"$reported"
  pass "every ci.yml job carries a finite timeout"
}

# Every job sits in exactly one tier, and the workflow carries exactly four
# distinct job-level timeouts: one per tier, no one-off numbers.
test_every_job_belongs_to_exactly_one_timeout_tier() {
  local expected actual distinct
  # shellcheck disable=SC2086
  expected=$(printf '%s\n' $FAST_TIER_JOBS $NORMAL_TIER_JOBS $HEAVY_TIER_JOBS $WATCHER_TIER_JOBS | LC_ALL=C sort)
  [ "$(printf '%s\n' "$expected" | LC_ALL=C sort -u)" = "$expected" ] \
    || fail "a job is listed in more than one timeout tier:"$'\n'"$expected"
  actual=$(workflow_jobs | LC_ALL=C sort) || fail "could not list ci.yml jobs"
  [ "$actual" = "$expected" ] \
    || fail "ci.yml jobs and the timeout tiers disagree; every job must join one tier"$'\n'"workflow: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"tiers: $(printf '%s' "$expected" | tr '\n' ' ')"
  distinct=$(for job in $expected; do job_timeout "$job"; done | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$distinct" = 4 ] \
    || fail "ci.yml must carry exactly four distinct job timeouts (fast, normal, heavy, watcher), got $distinct"
  pass "every ci.yml job belongs to one of the four timeout tiers"
}

# Fast tier: seconds-long checks share one short tripwire in the 5-10 minute band.
test_fast_tier_shares_one_short_tripwire() {
  local fast
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  [ "$fast" -ge 5 ] && [ "$fast" -le 10 ] \
    || fail "fast tier must be a 5-10 minute hang tripwire, got $fast"
  pass "fast tier jobs share one $fast minute tripwire"
}

# Normal tier: every test or lint lane shares ONE fixed 60-minute budget,
# above the fast tier. That budget is a hang tripwire, not a packing estimate.
test_normal_tier_shares_one_budget() {
  local fast normal
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  [ "$normal" -gt "$fast" ] \
    || fail "normal tier ($normal) must exceed the fast tier ($fast)"
  [ "$normal" = 60 ] \
    || fail "normal tier must be the single 60-minute shared budget, got $normal"
  pass "normal tier jobs share one $normal minute budget"
}

# Heavy tier: Herdr alone carries a job-level last-resort backstop above the
# normal tier, while its family-run step owns a tighter tripwire so the
# always() cleanup and timing upload still run after a hang.
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop() {
  local normal heavy step
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  heavy=$(tier_timeout heavy $HEAVY_TIER_JOBS) || exit 1
  [ "$heavy" -gt "$normal" ] \
    || fail "heavy tier backstop ($heavy) must exceed the normal tier ($normal)"
  [ "$heavy" -ge 90 ] && [ "$heavy" -le 120 ] \
    || fail "heavy tier backstop must stay a 90-120 minute last resort, got $heavy"
  step=$(ruby -ryaml -e '
steps = YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("steps")
index = steps.index { |s| s["id"] == "run-real-herdr-family" }
raise "no run-real-herdr-family step" unless index
teardown = steps.index { |s| s["id"] == "cleanup-herdr-lab-sessions" }
raise "no cleanup-herdr-lab-sessions step" unless teardown
raise "teardown must follow the family-run step" unless teardown > index
raise "teardown must run under always()" unless steps[teardown]["if"].to_s.strip == "always()"
puts steps[index].fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" tests-herdr) || fail "could not read the Herdr family-run step"
  case "$step" in ''|*[!0-9]*) fail "the Herdr family-run step needs its own timeout-minutes, got $step" ;; esac
  [ "$step" = 60 ] \
    || fail "the Herdr family-run step must be the 60-minute tripwire, got $step"
  [ "$step" -lt "$heavy" ] \
    || fail "the Herdr step tripwire ($step) must stay below the job backstop ($heavy)"
  pass "Herdr keeps a $step minute step tripwire under a $heavy minute job backstop"
}

test_ci_matrices_match_executable_partitions() {
  ruby -ryaml -ropen3 - "$CI_WORKFLOW" "$ROOT" <<'RUBY' || fail "CI partition contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
root = ARGV[1]
# Each sharded lane runs exactly the shards pr-plan planned, under the lane
# name pr-plan read from the runner; a filtered matrix's job total is not the
# lane's shard count, so no lane may derive its name from it.
{
  "tests-portable-serial" => "serial",
  "tests-portable-family-parallel" => "family_parallel",
  "tests-herdr" => "herdr",
}.each do |job_name, key|
  job = jobs.fetch(job_name)
  strat = job.fetch("strategy")
  raise "#{job_name} must run the shard matrix pr-plan planned in #{key}" \
    unless strat.fetch("matrix").to_s.strip == "${{ fromJSON(needs.pr-plan.outputs.#{key}) }}"
  raise "pr-plan must publish its #{key} plan" unless jobs.fetch("pr-plan").fetch("outputs").key?(key)
  lanes = job.fetch("steps").flat_map { |s| s.fetch("env", {}).values }.grep(/matrix\.lane/)
  raise "#{job_name} must run the lane its planned matrix entry names" unless lanes == ["${{ matrix.lane }}"]
  raise "#{job_name} must not name its lane from the planned matrix's job total" if job.to_s.include?("job-total")
end
matrix = jobs.fetch("full-matrix").fetch("steps").find { |s| s["run"].to_s.include?("bin/fm-lint.sh") }
raise "full-matrix must run bin/fm-lint.sh partitions" unless matrix
parts = [1, 2, 3]
roots = parts.flat_map do |p|
  output, result = Open3.capture2(File.join(root, "bin/fm-lint.sh"), "--partition", "#{p}of#{parts.length}", "--list-files")
  raise "unsupported lint partition" unless result.success?
  output.lines.map(&:strip)
end
canonical, result = Open3.capture2({"CI" => "true"}, File.join(root, "bin/fm-lint.sh"), "--list-files")
raise "lint matrix loses or duplicates canonical roots" unless result.success? && roots.sort == canonical.lines.map(&:strip).sort
RUBY
  pass "CI matrices cover every executable serial lane and canonical lint root exactly once"
}

# Each parallel job's runner invocation is read from its parsed run step and
# split into words, so the check is the --lane and --jobs the runner receives,
# whichever spelling or flag order the step uses.
test_parallel_lanes_pass_the_modeled_job_count() {
  local coverage jobs family_jobs
  coverage=$("$ROOT/bin/fm-test-run.sh" --check-coverage 2>/dev/null)
  jobs=$(printf '%s\n' "$coverage" | sed -n 's/.*parallel_jobs=\([0-9][0-9]*\).*/\1/p')
  family_jobs=$(printf '%s\n' "$coverage" | sed -n 's/.*family_parallel_jobs=\([0-9][0-9]*\).*/\1/p')
  [ -n "$jobs" ] || fail "the runner did not report parallel_jobs, so CI cannot be checked against the model"
  [ -n "$family_jobs" ] || fail "the runner did not report family_parallel_jobs, so CI cannot be checked against the model"
  [ "$jobs" -gt 1 ] || fail "parallel_jobs must be greater than one, got $jobs"
  [ "$family_jobs" -gt 1 ] || fail "family_parallel_jobs must be greater than one, got $family_jobs"
  ruby -ryaml -rshellwords -ropen3 - "$CI_WORKFLOW" "$jobs" "$family_jobs" "$ROOT" <<'RUBY' || fail "portable parallel CI job count"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
want = ARGV[1]
want_family = ARGV[2]
parallel_jobs = jobs.keys.grep(/\Atests-portable-parallel/)
runner = File.join(ARGV[3], "bin/fm-test-run.sh")
out, status = Open3.capture2(runner, "--list-lanes")
expected = out.lines.map(&:strip).grep(/\Aportable-parallel-\d+\z/)
raise "parallel jobs do not match executable lanes" \
  unless status.success? && parallel_jobs.sort == expected.map { |lane| "tests-#{lane}" }.sort
expected.each do |lane|
  job = "tests-#{lane}"
  raise "#{job} must be one independent job, not a matrix" if jobs.fetch(job).key?("strategy")
  raise "timing aggregate must need #{job}" unless Array(jobs.fetch("tests-timing-aggregate")["needs"]).include?(job)
  raise "#{job} must upload its own timing artifact" unless jobs.fetch(job).fetch("steps").any? do |s|
    s.fetch("uses", "").start_with?("actions/upload-artifact@") && s.fetch("with")["name"] == "fm-test-timing-#{lane}"
  end
  commands = jobs.fetch(job).fetch("steps").map { |s| s["run"] }.compact.flat_map do |run|
    run.gsub(/\\\n/, " ").lines.reject { |l| l.strip.start_with?("#") }.map { |l| Shellwords.split(l) }
  end.select { |words| words.first == "bin/fm-test-run.sh" }
  raise "#{job} must invoke bin/fm-test-run.sh exactly once, got #{commands.length}" unless commands.length == 1
  words = commands.first.drop(1)
  options = {}
  index = 0
  while index < words.length
    word = words[index]
    if (match = word.match(/\A--(lane|jobs)=(.*)\z/))
      options[match[1]] = match[2]
    elsif %w[--lane --jobs].include?(word)
      options[word.delete_prefix("--")] = words[index + 1]
      index += 1
    end
    index += 1
  end
  raise "#{job} must run --lane #{lane}, got #{options["lane"].inspect}" unless options["lane"] == lane
  raise "#{job} must pass --jobs #{want}, the count CI runs and the model starts from, got #{options["jobs"].inspect}" \
    unless options["jobs"] == want
  if lane == "portable-parallel-1"
    skip_index = words.index("--fail-on-gate-skip")
    raise "#{job} must fail on a skipped Pi typecheck" \
      unless skip_index && words[skip_index + 1] == "Pi extension typecheck prerequisite not found"
  end
end
pi_lane, pi_status = Open3.capture2(runner, "--list", "--lane", "portable-parallel-1")
raise "Pi typecheck must run on its provisioned shard" \
  unless pi_status.success? && pi_lane.lines.map(&:strip).include?("tests/fm-pi-primary-types.test.sh")
fam_cmds = jobs.fetch("tests-portable-family-parallel").fetch("steps").map { |s| s["run"] }.compact.flat_map do |run|
  run.gsub(/\\\n/, " ").lines.reject { |l| l.strip.start_with?("#") }.map { |l| Shellwords.split(l) }
end.select { |words| words.first == "bin/fm-test-run.sh" }
raise "tests-portable-family-parallel must invoke bin/fm-test-run.sh exactly once" unless fam_cmds.length == 1
fam_words = fam_cmds.first.drop(1)
fam_jobs_idx = fam_words.index("--jobs")
fam_jobs_val = fam_jobs_idx ? fam_words[fam_jobs_idx + 1] : nil
raise "tests-portable-family-parallel must pass --jobs #{want_family}, got #{fam_jobs_val.inspect}" unless fam_jobs_val == want_family
RUBY
  pass "portable parallel and family-parallel jobs pass the modeled concurrency"
}

# Resolve every job-level if: under simulated push, workflow_dispatch, and pull
# request contexts (GitHub's implicit success() included), then run the real
# CI gate step on the simulated needs results, including injected failures.
test_pr_scope_job_predicates_and_ci_gate() {
  ruby -ryaml -rjson -ropen3 - "$CI_WORKFLOW" <<'RUBY' || fail "split PR/main CI predicates and CI gate"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
pr_trigger = doc.fetch(true).fetch("pull_request")
pr_types = pr_trigger.fetch("types", %w[opened synchronize reopened])
raise "pull_request must not run on label edits, got types #{pr_types.inspect}" if pr_types.include?("labeled")
# pr-plan publishes run_full, run_macos, full_matrix (for full runs), and one
# plan per shard lane job (for narrow PRs).
lane_keys = {
  "tests-portable-parallel-1" => "parallel_1", "tests-portable-parallel-2" => "parallel_2",
  "tests-portable-parallel-3" => "parallel_3", "tests-portable-family-parallel" => "family_parallel",
  "tests-portable-serial" => "serial", "tests-herdr" => "herdr",
}
raise "pr-plan outputs must be exactly run_full, run_macos, full_matrix, verify_tools, lint_matrix and one plan per shard lane job" \
  unless jobs.fetch("pr-plan").fetch("outputs").keys.sort == (%w[run_full run_macos full_matrix verify_tools lint_matrix] + lane_keys.values).sort
raise "pr-plan must plan every event, not only pull requests" if jobs.fetch("pr-plan").key?("if")
gate = jobs.fetch("ci-gate")
raise "ci-gate must need every other job" unless Array(gate["needs"]).sort == (jobs.keys - ["ci-gate"]).sort
gate_steps = gate.fetch("steps").select { |s| s.key?("run") }
raise "ci-gate must have one run step" unless gate_steps.length == 1
gate_step = gate_steps.first

repository = "MrGTV-love/firstmate"
evaluate = lambda do |job_name, results, ctx|
  job = jobs.fetch(job_name)
  needs = Array(job["needs"])
  expr = job.fetch("if", "").to_s.strip
  expr = expr[3..-3].strip if expr.start_with?("${{") && expr.end_with?("}}")
  expr = "true" if expr.empty?
  expr = "success() && (#{expr})" unless expr.match?(/\b(always|cancelled|failure|success)\(\)/)
  resolved = expr.gsub(/\b(always|cancelled|failure|success)\(\)/) do
    case Regexp.last_match(1)
    when "always" then "true"
    when "cancelled" then "false"
    when "failure" then needs.any? { |n| %w[failure cancelled].include?(results.fetch(n)) }.to_s
    else needs.all? { |n| results.fetch(n) == "success" }.to_s
    end
  end
  resolved = resolved.gsub(/github\.event_name|github\.repository|github\.event\.pull_request\.head\.repo\.full_name|needs\.[\w-]+\.(?:result|outputs\.\w+)/) do |ref|
    case ref
    when "github.event_name" then JSON.generate(ctx.fetch(:event))
    when "github.repository" then JSON.generate(repository)
    when "github.event.pull_request.head.repo.full_name"
      JSON.generate(ctx.fetch(:event) == "pull_request" ? ctx.fetch(:head_repo, repository) : "")
    else
      _, need, kind, key = ref.split(".", 4)
      raise "#{job_name} reads #{need}, which it does not need" unless needs.include?(need)
      JSON.generate(kind == "result" ? results.fetch(need) : ctx.fetch(:outputs).fetch(need, {}).fetch(key, ""))
    end
  end
  leftover = resolved.gsub(/"[^"]*"|'[^']*'|true|false|&&|\|\||==|!=|[!()\s]/, "")
  raise "#{job_name} if: has an unmodeled token #{leftover.inspect} in #{expr.inspect}" unless leftover.empty?
  eval(resolved) # The fixture resolves workflow predicates, not shell source.
end

simulate = lambda do |ctx|
  results = {}
  pending = jobs.keys
  until pending.empty?
    ready = pending.select { |j| Array(jobs.fetch(j)["needs"]).all? { |n| results.key?(n) } }
    raise "ci.yml needs graph has a cycle" if ready.empty?
    ready.each do |j|
      results[j] = evaluate.call(j, results, ctx) ? ctx.fetch(:results, {}).fetch(j, "success") : "skipped"
    end
    pending -= ready
  end
  results
end

run_gate = lambda do |results, ctx|
  needs = Array(gate["needs"]).reject { |n| results.fetch(n) == "missing" }.each_with_object({}) do |n, h|
    h[n] = {"result" => results.fetch(n), "outputs" => ctx.fetch(:outputs).fetch(n, {})}
  end
  _out, status = Open3.capture2e({"NEEDS_JSON" => JSON.generate(needs)}, "bash", "-eu", "-c", gate_step.fetch("run"))
  status.success?
end

lanes = lane_keys.keys
full = %w[full-matrix macos-stock-bash tests-timing-aggregate]
always = %w[pr-plan test-coverage invariants ci-gate]
narrow = %w[lint-pr tests-timing-aggregate]
watch = %w[cancel-on-failure]
# A plan as pr-plan records it; full runs populate full_matrix and narrow runs
# populate only the planned per-lane outputs.
plan = lambda do |run_full, planned = [], macos = "false", tools = "false"|
  outputs = {"run_full" => run_full, "run_macos" => macos, "full_matrix" => run_full == "true" ? "planned" : "", "verify_tools" => tools}
  lane_keys.each { |job, key| outputs[key] = (run_full != "true" && planned.include?(job)) ? "planned" : "" }
  {"pr-plan" => outputs}
end
full_plan = plan.call("true", lanes)
some = %w[tests-portable-parallel-2 tests-portable-serial]
cases = {
  "push to main" => [{event: "push", outputs: full_plan}, always + full, true],
  "workflow_dispatch" => [{event: "workflow_dispatch", outputs: full_plan}, always + full, true],
  "push whose plan failed" => [{event: "push", outputs: {}, results: {"pr-plan" => "failure"}}, always, false],
  "push with failed test-coverage still runs full-matrix and fails gate" => [{event: "push", outputs: full_plan, results: {"test-coverage" => "failure"}}, always + full, false],
  "PR selecting no test" => [{event: "pull_request", outputs: plan.call("false")}, always + narrow + watch, true],
  "narrow PR" => [{event: "pull_request", outputs: plan.call("false", some)}, always + narrow + some + watch, true],
  "narrow PR selecting a Herdr suite" => [{event: "pull_request", outputs: plan.call("false", ["tests-herdr"])}, always + narrow + ["tests-herdr"] + watch, true],
  "narrow PR touching shell" => [{event: "pull_request", outputs: plan.call("false", [], "true")}, always + narrow + ["macos-stock-bash"] + watch, true],
  "ordinary fork PR" => [{event: "pull_request", head_repo: "outsider/firstmate", outputs: plan.call("false")}, always + narrow, true],
  "escalated fork PR" => [{event: "pull_request", head_repo: "outsider/firstmate", outputs: full_plan}, always + full, true],
  "escalated PR" => [{event: "pull_request", outputs: full_plan}, always + full + watch, true],
  "PR whose plan failed" => [{event: "pull_request", outputs: {}, results: {"pr-plan" => "failure"}}, always, false],
  "PR changing the tool registry" => [{event: "pull_request", outputs: plan.call("true", lanes, "true", "true")}, always + full + watch + ["tool-assets"], true],
  "PR changing the tool registry with a failed asset check" => [{event: "pull_request", outputs: plan.call("true", lanes, "true", "true"), results: {"tool-assets" => "failure"}}, always + full + watch + ["tool-assets"], false],
  "PR changing the tool registry with a skipped asset check" => [{event: "pull_request", outputs: plan.call("true", lanes, "true", "true"), results: {"tool-assets" => "skipped"}}, always + full + watch + ["tool-assets"], false],
  "PR changing the tool registry with a skipped macOS resolution" => [{event: "pull_request", outputs: plan.call("true", lanes, "true", "true"), results: {"macos-stock-bash" => "skipped"}}, always + full + watch + ["tool-assets"], false],
  "narrow PR with a failed planned shard" => [{event: "pull_request", outputs: plan.call("false", some), results: {"tests-portable-serial" => "failure"}}, always + narrow + some + watch, false],
  "narrow PR with a planned lane that never ran" => [{event: "pull_request", outputs: plan.call("false", some), results: {"tests-portable-serial" => "skipped"}}, always + narrow + some + watch, false],
  "narrow PR with failed changed lint" => [{event: "pull_request", outputs: plan.call("false", some), results: {"lint-pr" => "failure"}}, always + narrow + some + watch, false],
  "escalated PR with a cancelled full-matrix" => [{event: "pull_request", outputs: full_plan, results: {"full-matrix" => "cancelled"}}, always + full + watch, false],
  "escalated PR whose full-matrix never ran" => [{event: "pull_request", outputs: full_plan, results: {"full-matrix" => "skipped"}}, always + full + watch, false],
  "PR touching Herdr and shell, cancelled after its changed lanes passed" => [{event: "pull_request", outputs: plan.call("false", ["tests-herdr"], "true"),
      results: {"tests-herdr" => "cancelled", "macos-stock-bash" => "cancelled", "cancel-on-failure" => "cancelled"}}, always + narrow + watch + %w[tests-herdr macos-stock-bash], false],
  "escalated PR cancelled from outside while the cancel job polled" => [{event: "pull_request", outputs: full_plan, results: {"cancel-on-failure" => "cancelled"}}, always + full + watch, false],
  "escalated PR stopped by the cancel job after a full-matrix failure" => [{event: "pull_request", outputs: full_plan,
      results: {"full-matrix" => "failure", "macos-stock-bash" => "cancelled", "tests-timing-aggregate" => "skipped", "cancel-on-failure" => "cancelled"}}, always + full + watch, false],
  "push with no full-matrix result" => [{event: "push", outputs: full_plan, results: {"full-matrix" => "skipped"}}, always + full, false],
  "push with a failed full-matrix" => [{event: "push", outputs: full_plan, results: {"full-matrix" => "failure"}}, always + full, false],
  "push with a skipped coverage guard" => [{event: "push", outputs: full_plan, results: {"test-coverage" => "skipped"}}, always + full, false],
}
lanes.grep(/\Atests-portable-parallel-/).product(%w[failure cancelled skipped missing]).each do |job, outcome|
  cases["narrow PR planning #{job} with it #{outcome}"] =
    [{event: "pull_request", outputs: plan.call("false", [job]), results: {job => outcome}}, always + narrow + [job] + watch, false]
end
cases.each do |label, (ctx, expected_ran, gate_passes)|
  results = simulate.call(ctx)
  ran = results.reject { |_, r| r == "skipped" }.keys
  ran |= ctx.fetch(:results, {}).select { |_, r| r == "skipped" }.keys
  raise "#{label}: ran #{ran.sort.inspect}, expected #{expected_ran.sort.inspect}" unless ran.sort == expected_ran.sort
  raise "#{label}: CI gate #{gate_passes ? "refused" : "accepted"} #{results.inspect}" unless run_gate.call(results, ctx) == gate_passes
end
RUBY
  pass "job predicates run the full matrix on main and escalated PRs and only the planned shards on a narrow PR, and CI gate passes only when every planned shard passed"
}

# Run the real pr-plan step on fixture merge commits of a copy of this working
# tree and assert the scope and the shard plan it records. A full plan lists
# every CI shard lane; any other plan lists exactly the lanes holding a test
# of the selection it uploads, and each planned lane's --only-file run keeps
# just those tests. A row whose expected outputs are nil asserts a refusal.
test_pr_plan_scope_on_fixture_merges() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-pr-plan.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  mkdir -p "$tmp/repo"
  (cd "$ROOT" && git ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$tmp/repo" \
    || fail "could not copy the working tree into the pr-plan fixture"
  ruby -ryaml -rjson -ropen3 -rfileutils - "$CI_WORKFLOW" "$tmp/repo" "$tmp" <<'RUBY' || fail "pr-plan scope on fixture merges"
plan = YAML.load_file(ARGV[0]).fetch("jobs").fetch("pr-plan")
dir = ARGV[1]
scratch = ARGV[2]
step = plan.fetch("steps").find { |s| s["id"] == "plan" } or raise "pr-plan has no plan step"
raise "the plan step must run on every event" if step.key?("if")
env_spec = step.fetch("env")
raise "the plan step must read the event name" unless env_spec.fetch("EVENT_NAME") == "${{ github.event_name }}"
label_expr = env_spec.fetch("HAS_FULL_CI_LABEL")
match = label_expr.match(/\A\$\{\{\s*contains\(github\.event\.pull_request\.labels\.\*\.name,\s*'([^']+)'\)\s*\}\}\z/)
raise "unmodeled HAS_FULL_CI_LABEL expression #{label_expr.inspect}" unless match
upload = plan.fetch("steps").find { |s| s.fetch("with", {})["name"] == "fm-test-selection" } \
  or raise "pr-plan must upload the selected test list as fm-test-selection"
raise "the selection upload must follow the plan and skip a full plan" \
  unless upload["if"].to_s.strip == "steps.plan.outputs.run_full != 'true'"
raise "the selection upload must replace an earlier attempt's list" unless upload.fetch("with")["overwrite"] == true
git = lambda do |*args|
  out, status = Open3.capture2e("git", "-C", dir, *args)
  raise out unless status.success?
  out.strip
end
runner = lambda do |*args|
  out, status = Open3.capture2e(File.join(dir, "bin/fm-test-run.sh"), *args, chdir: dir)
  raise "fm-test-run.sh #{args.join(" ")} failed:\n#{out}" unless status.success?
  out.lines.map(&:strip).reject(&:empty?)
end
git.call("init", "-q")
git.call("config", "user.name", "fixture")
git.call("config", "user.email", "fixture@example.invalid")
git.call("add", "-A")
git.call("commit", "-qm", "base")
base = git.call("rev-parse", "HEAD")
# The CI shard lanes and the tests each holds, read lane by lane.
shard_lane = /\A(?:portable-parallel-\d+|(?:portable-family-parallel|portable-serial|real-herdr-gated)-\d+of\d+)\z/
all_lanes = runner.call("--list-lanes").grep(shard_lane)
members = all_lanes.map { |lane| Thread.new { [lane, runner.call("--list", "--lane", lane)] } }.map(&:value).to_h
# Joined at run time so this file never names the path, which would map it to
# this suite through the selector's reference scan.
unmapped = File.join("fixture-unmapped-area", "notes.txt")
full = {"run_full" => "true", "run_macos" => "false", "verify_tools" => "false"}
narrow = {"run_full" => "false", "run_macos" => "false", "verify_tools" => "false"}
shell = {"run_full" => "false", "run_macos" => "true", "verify_tools" => "false"}
canary = runner.call("--list", "--lane", "portable-parallel-1")
[
  ["push to main", "README.md", [], "push", full, "event:push"],
  ["two-file docs", ["README.md", "docs/architecture.md"], [], "pull_request", narrow, "changed-gate", "serial"],
  ["shell change", "tests/fm-brief.test.sh", [], "pull_request", shell, "changed-gate"],
  ["full-ci label", "README.md", ["full-ci"], "pull_request", full, "label:full-ci"],
  ["unrelated label", "README.md", ["docs"], "pull_request", narrow, "changed-gate"],
  ["core infra", ".github/workflows/ci.yml", [], "pull_request", narrow, "core-infra:.github/workflows/ci.yml"],
  ["core runner engine", "bin/fm-test-run.sh", [], "pull_request", shell, "core-infra:bin/fm-test-run.sh"],
  ["core test library", "tests/lib.sh", [], "pull_request", shell, "core-infra:tests/lib.sh"],
  ["base library plus mapped", ["tests/lib.sh", "bin/fm-update.sh"], [], "pull_request", shell, "core-infra:tests/lib.sh"],
  ["base PATH asset with direct readers", "tests/assets/fake-bin/df", [], "pull_request", narrow, "changed-gate"],
  ["tool registry", "bin/fm-tools.tsv", [], "pull_request", narrow.merge("run_macos" => "true", "verify_tools" => "true"), "core-infra:bin/fm-tools.tsv"],
  ["weight hints manifest", "tests/manifests/weight-hints.tsv", [], "pull_request", narrow, "changed-gate"],
  ["family tests manifest", "tests/manifests/families/pure-contract-unit.tests", [], "pull_request", narrow, "changed-gate"],
  ["broad selection", "bin/fm-pr-merge.sh", [], "pull_request", shell, "changed-gate"],
  ["backend lib", "bin/fm-backend.sh", [], "pull_request", shell, "changed-gate"],
  ["Herdr suite", "tests/fm-backend-herdr-smoke.test.sh", [], "pull_request", shell, "changed-gate"],
  ["unmapped path", unmapped, [], "pull_request", narrow, "unmapped-path:#{unmapped}"],
  ["unmapped plus mapped", [unmapped, "bin/fm-update.sh"], [], "pull_request", shell, "unmapped-path:#{unmapped}"],
  ["full-ci label with an unmapped path", unmapped, ["full-ci"], "pull_request", full, "label:full-ci"],
  ["invalid path rule",
   [["tests/manifests/families/pure-contract-unit.paths", "fixture-invalid-area/*\tno-such-family\n"],
    File.join("fixture-invalid-area", "notes.txt")],
   [], "pull_request", nil, "invalid path rule matched source path"],
].each do |label, paths, labels, event, want, reason, unplanned_key|
  git.call("checkout", "-q", "--detach", base)
  Array(paths).each do |entry|
    path, text = Array(entry)
    file = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.open(file, "a") { |f| f.write(text || "\n# pr-plan fixture change\n") }
  end
  git.call("add", "-A")
  git.call("commit", "-qm", "change #{label}")
  head = git.call("rev-parse", "HEAD")
  git.call("checkout", "-q", "--detach", base)
  git.call("merge", "--no-ff", "-qm", "merge", head)
  temp = File.join(scratch, "runner-temp-#{label.tr(" ", "-")}")
  FileUtils.mkdir_p(temp)
  output = File.join(temp, "outputs")
  File.write(output, "")
  env = {"GITHUB_OUTPUT" => output, "RUNNER_TEMP" => temp, "EVENT_NAME" => event,
         "HAS_FULL_CI_LABEL" => labels.include?(match[1]).to_s}
  log, status = Open3.capture2e(env, "bash", "-eu", "-c", step.fetch("run"), chdir: dir)
  if want.nil?
    raise "#{label}: plan step succeeded, expected a refusal:\n#{log}" if status.success?
    raise "#{label}: expected refusal #{reason}, log was #{log}" unless log.include?(reason)
    next
  end
  raise "#{label}: plan step failed:\n#{log}" unless status.success?
  got = File.readlines(output, chomp: true).map { |l| l.split("=", 2) }.to_h
  raise "#{label}: expected reason #{reason}, log was #{log}" unless log.match?(/reason=#{Regexp.escape(reason)}/)
  raise "#{label}: recorded #{got.inspect}, expected #{want.inspect}" \
    unless got.slice("run_full", "run_macos", "verify_tools") == want
  planned = []
  (1..3).each do |k|
    value = got.fetch("parallel_#{k}", "")
    raise "#{label}: parallel_#{k} must be true or empty, got #{value.inspect}" unless ["", "true"].include?(value)
    planned << "portable-parallel-#{k}" if value == "true"
  end
  {"family_parallel" => "portable-family-parallel-", "serial" => "portable-serial-", "herdr" => "real-herdr-gated-"}.each do |key, prefix|
    value = got.fetch(key, "")
    next if value.empty?
    entries = JSON.parse(value).fetch("include")
    raise "#{label}: #{key} plans an empty matrix" if entries.empty?
    entries.each do |e|
      raise "#{label}: #{key} entry #{e.inspect} is not a #{prefix} shard named by its index" \
        unless e.keys.sort == %w[lane shard] && e["shard"].is_a?(Integer) && e["lane"].match?(/\A#{prefix}#{e["shard"]}of\d+\z/)
      planned << e.fetch("lane")
    end
  end
  raise "#{label}: lane outside the runner's shard lanes: #{(planned - all_lanes).inspect}" unless (planned - all_lanes).empty?
  if want["run_full"] == "true"
    raise "#{label}: a full plan must not populate per-lane PR outputs, got #{planned.inspect}" unless planned.empty?
    fm_raw = got.fetch("full_matrix", "")
    raise "#{label}: full_matrix output missing" if fm_raw.empty?
    fm_entries = JSON.parse(fm_raw).fetch("include")
    fm_lanes = fm_entries.map { |e| e["lane"].to_s }.reject(&:empty?)
    raise "#{label}: full_matrix must list every shard lane, missing #{(all_lanes - fm_lanes).inspect}" \
      unless fm_lanes.sort == all_lanes.sort
    raise "#{label}: full_matrix must include 3 lint partitions and cpu-pass-concurrency" \
      unless fm_entries.count { |e| e["kind"] == "lint" } == 3 && fm_entries.count { |e| e["kind"] == "cpu-pass-concurrency" } == 1
    next
  end
  raise "#{label}: a narrow plan must leave full_matrix empty" unless got.fetch("full_matrix", "").empty?
  lm_raw = got.fetch("lint_matrix", "")
  raise "#{label}: lint_matrix output missing" if lm_raw.empty?
  lm_entries = JSON.parse(lm_raw).fetch("include")
  lint_roots, l_status = Open3.capture2(File.join(dir, "bin/fm-lint.sh"), "--changed-base", "HEAD^1", "--list-files", chdir: dir)
  raise "#{label}: fm-lint --changed-base --list-files failed" unless l_status.success?
  lint_count = lint_roots.lines.reject { |l| l.strip.empty? }.length
  expected_lm = lint_count > 120 ?
    [{"shard" => 1, "of" => 3, "spec" => "1of3"}, {"shard" => 2, "of" => 3, "spec" => "2of3"}, {"shard" => 3, "of" => 3, "spec" => "3of3"}] :
    [{"shard" => 1, "of" => 1, "spec" => "1of1"}]
  raise "#{label}: expected lint_matrix #{expected_lm.inspect} for #{lint_count} roots, got #{lm_entries.inspect}" \
    unless lm_entries == expected_lm
  raise "#{label}: bin/fm-backend.sh should stay bounded to <=9 lint roots and 1 shard, got #{lint_count}" \
    if paths == "bin/fm-backend.sh" && (lint_count < 1 || lint_count > 9)
  selection = File.join(temp, "fm-test-selection", "selected.txt")
  raise "#{label}: no selected test list at #{selection}" unless File.file?(selection)
  selected = File.readlines(selection, chomp: true).reject(&:empty?)
  if paths == "tests/lib.sh"
    raise "#{label}: expected canary shard selection, got #{selected.inspect}" unless selected == canary
    raise "#{label}: expected only portable-parallel-1, got #{planned.inspect}" unless planned == ["portable-parallel-1"]
  elsif reason.start_with?("unmapped-path:") || label == "base library plus mapped" || label == "base PATH asset with direct readers"
    mapped = runner.call("--changed", "--changed-mapped-only", "--base", "HEAD^1", "--list").reject { |l| l.start_with?("fm-test-run:") }
    expected_sel = (mapped + canary).uniq
    raise "#{label}: uploaded #{selected.inspect}, expected #{expected_sel.inspect}" unless selected == expected_sel
    raise "#{label}: must include mapped tests/fm-update.test.sh alongside canary" \
      if (label == "unmapped plus mapped" || label == "base library plus mapped") && !selected.include?("tests/fm-update.test.sh")
    raise "#{label}: must include mapped tests/fm-disk-floor.test.sh alongside canary" \
      if label == "base PATH asset with direct readers" && !selected.include?("tests/fm-disk-floor.test.sh")
    raise "#{label}: scoped PR must not fan out to all #{all_lanes.length} shards" unless planned.length < all_lanes.length
  elsif reason.start_with?("core-infra:")
    expected_sel = (runner.call("--changed", "--base", "HEAD^1", "--list") + canary).uniq
    raise "#{label}: uploaded #{selected.inspect}, expected #{expected_sel.inspect}" unless selected == expected_sel
    raise "#{label}: core-infra PR must not fan out to all #{all_lanes.length} shards" unless planned.length < all_lanes.length
  else
    raise "#{label}: uploaded #{selected.inspect}, not the changed-test selection" \
      unless selected == runner.call("--changed", "--base", "HEAD^1", "--list")
  end
  holding = all_lanes.select { |lane| !(members.fetch(lane) & selected).empty? }
  raise "#{label}: planned #{planned.sort.inspect}, the lanes holding a selected test are #{holding.sort.inspect}" \
    unless planned.sort == holding.sort
  raise "#{label}: must plan no #{unplanned_key} shard, got #{got[unplanned_key].inspect}" \
    if unplanned_key && !got.fetch(unplanned_key, "").empty?
  holding.first(2).each do |lane|
    kept = runner.call("--list", "--lane", lane, "--only-file", selection)
    raise "#{label}: #{lane} --only-file kept #{kept.inspect}, expected #{(members.fetch(lane) & selected).inspect}" \
      unless kept == members.fetch(lane) & selected
  end
end
RUBY
  pass "pr-plan consolidates full runs on main/full-ci, bounds core-infra and unmapped PRs to changed/canary shards, and still refuses an invalid path rule"
}

# A lane's --only-file keeps just the tests the list names, --list-lanes with
# it names only the lanes holding one, a lane holding none runs nothing, and a
# list naming anything but a test script is refused.
test_only_file_filters_lanes_to_the_listed_tests() {
  local tmp runner=$ROOT/bin/fm-test-run.sh serial_lane a b out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-only-file.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  serial_lane=$("$runner" --list-lanes | grep -m1 '^portable-serial-2of') || fail "no second serial shard lane"
  a=$("$runner" --list --lane portable-parallel-1 | sed -n 2p)
  b=$("$runner" --list --lane "$serial_lane" | sed -n 1p)
  [ -n "$a" ] && [ -n "$b" ] || fail "could not read two shard members"
  printf '%s\n%s\n' "$a" "$b" >"$tmp/selected"
  out=$("$runner" --list --lane portable-parallel-1 --only-file "$tmp/selected") || fail "--only-file --list failed"
  [ "$out" = "$a" ] || fail "portable-parallel-1 --only-file kept [$out], expected [$a]"
  out=$("$runner" --list-lanes --only-file "$tmp/selected") || fail "--list-lanes --only-file failed"
  [ "$out" = "$(printf '%s\n' portable-parallel-1 portable-serial "$serial_lane")" ] \
    || fail "--list-lanes --only-file listed [$out], expected portable-parallel-1, portable-serial and $serial_lane"
  printf '%s\n' "$b" >"$tmp/other"
  rc=0
  out=$("$runner" --lane portable-parallel-1 --only-file "$tmp/other" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a lane holding no listed test must run nothing and pass, exit $rc: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=0" "a lane holding no listed test ran tests"
  printf 'README.md\n' >"$tmp/bad"
  rc=0
  out=$("$runner" --list --lane portable-parallel-1 --only-file "$tmp/bad" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a list naming a non-test path must be refused with exit 2, got $rc: $out"
  assert_contains "$out" "README.md" "the refusal must name the bad entry"
  rc=0
  out=$("$runner" --list-lanes --only-file "$tmp/missing" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a missing --only-file list must be refused with exit 2, got $rc: $out"
  pass "--only-file keeps a lane to its listed tests, --list-lanes names only the lanes holding one, and a bad list is refused"
}

# Run each shard lane job's real run step against a stub runner that records
# its arguments: a narrow plan runs the planned lane filtered to the downloaded
# selection, and a full plan runs the whole lane.
test_lane_jobs_filter_to_the_selection_on_a_narrow_plan() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-lane-steps.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  mkdir -p "$tmp/bin"
  # shellcheck disable=SC2016  # the stub's own unexpanded text
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"$FM_STUB_ARGS"\n' >"$tmp/bin/fm-test-run.sh"
  chmod +x "$tmp/bin/fm-test-run.sh"
  ruby -ryaml -ropen3 - "$CI_WORKFLOW" "$tmp" <<'RUBY' || fail "lane jobs and the selection"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
dir = ARGV[1]
{"tests-portable-parallel-1" => "portable-parallel-1", "tests-portable-parallel-2" => "portable-parallel-2",
 "tests-portable-parallel-3" => "portable-parallel-3", "tests-portable-family-parallel" => "portable-family-parallel-2of8",
 "tests-portable-serial" => "portable-serial-2of19", "tests-herdr" => "real-herdr-gated-2of3"}.each do |job_name, lane|
  steps = jobs.fetch(job_name).fetch("steps")
  run_at = steps.index { |s| s["run"].to_s.include?("bin/fm-test-run.sh") } or raise "#{job_name} runs no lane"
  fetch_at = steps.index { |s| s.fetch("with", {})["name"] == "fm-test-selection" }
  raise "#{job_name} must download the selection before its run step" unless fetch_at && fetch_at < run_at
  fetch = steps[fetch_at]
  raise "#{job_name} must download the selection only on a narrow plan" \
    unless fetch["uses"].start_with?("actions/download-artifact@") && fetch["if"].to_s.strip == "needs.pr-plan.outputs.run_full != 'true'"
  raise "#{job_name} must download into the runner temp selection directory" \
    unless fetch.fetch("with")["path"] == "${{ runner.temp }}/fm-test-selection"
  %w[true false].each do |run_full|
    context = {"matrix.lane" => lane, "matrix.shard" => "2", "needs.pr-plan.outputs.run_full" => run_full}
    expand = ->(v) { v.to_s.gsub(/\$\{\{\s*(.*?)\s*\}\}/) { context.fetch(Regexp.last_match(1)) } }
    env = steps[run_at].fetch("env", {}).to_h { |k, v| [k, expand.call(v)] }
    env.merge!("RUNNER_TEMP" => dir, "FM_STUB_ARGS" => "#{dir}/args")
    out, status = Open3.capture2e(env, "bash", "-eu", "-c", expand.call(steps[run_at]["run"]), chdir: dir)
    raise "#{job_name} run step failed:\n#{out}" unless status.success?
    args = File.readlines("#{dir}/args", chomp: true)
    raise "#{job_name} ran #{args.inspect}, not --lane #{lane}" unless args.each_cons(2).include?(["--lane", lane])
    only = args.each_cons(2).find { |a, _| a == "--only-file" }
    want = run_full == "true" ? nil : ["--only-file", "#{dir}/fm-test-selection/selected.txt"]
    raise "#{job_name} with run_full=#{run_full} passed #{only.inspect}, expected #{want.inspect}" unless only == want
  end
end
RUBY
  pass "each shard lane job runs its planned lane filtered to the downloaded selection on a narrow plan and whole on a full plan"
}

test_family_parallel_shards_are_family_pure() {
  local shards
  shards=$("$ROOT/bin/fm-test-run.sh" --list-lanes | grep -c '^portable-family-parallel-[0-9]*of[0-9]*$')
  [ "$shards" -gt 0 ] || fail "no portable-family-parallel shards listed"
  # Verify family purity directly via the runner's own family classifier.
  python3 - "$ROOT" "$shards" <<'PY' || fail "family-parallel shard purity check"
import subprocess, sys
root, shards = sys.argv[1], int(sys.argv[2])
safe_fams = subprocess.check_output([f"{root}/bin/fm-test-run.sh", "--list-concurrent-safe-families"], text=True).splitlines()
by_fam = {}
for fam in safe_fams:
    if not fam.strip():
        continue
    scripts = subprocess.check_output([f"{root}/bin/fm-test-run.sh", "--family", fam, "--list"], text=True).splitlines()
    for s in scripts:
        if s.strip():
            by_fam[s.strip()] = fam.strip()

seen = set()
for k in range(1, shards + 1):
    scripts = [s.strip() for s in subprocess.check_output(
        [f"{root}/bin/fm-test-run.sh", "--lane", f"portable-family-parallel-{k}of{shards}", "--list"], text=True
    ).splitlines() if s.strip()]
    if not scripts:
        raise SystemExit(f"shard {k}of{shards} is empty")
    fams = {by_fam[s] for s in scripts}
    if len(fams) != 1:
        raise SystemExit(f"shard {k}of{shards} mixed multiple families: {sorted(fams)}")
    overlap = seen.intersection(scripts)
    if overlap:
        raise SystemExit(f"shard {k}of{shards} duplicated scripts: {sorted(overlap)}")
    seen.update(scripts)
PY
  pass "every portable-family-parallel shard is single-family pure with zero cross-family barriers"
}

test_lint_changed_base_overrides_ci_full_inventory() {
  local tmp repo out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint-changed-base.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin/backends" "$repo/tests" "$tmp/fakebin"
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-lint-cache.pl" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-tools-lib.sh" "$ROOT/bin/fm-tool.sh" "$ROOT/bin/fm-tools.tsv" "$repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-lint-workflows.sh"
  chmod +x "$repo/bin/fm-lint.sh" "$repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/fakebin/shellcheck"
  chmod +x "$tmp/fakebin/shellcheck"
  # Lint never takes ShellCheck from PATH: register the fake as this run's pin.
  "$ROOT/tests/fm-tool-fake-fixture.sh" "$ROOT/bin/fm-tools.tsv" "$tmp/fm-tools.tsv" "$tmp/tools" \
    shellcheck "$tmp/fakebin/shellcheck" >/dev/null || fail "could not register the fake ShellCheck"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/a.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/b.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/backends/stub.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/tests/t.test.sh"
  git -C "$repo" init -q
  git -C "$repo" config user.name fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" add .
  git -C "$repo" commit -qm base
  git -C "$repo" checkout -qb feat
  printf '# changed\n' >> "$repo/bin/a.sh"
  git -C "$repo" add bin/a.sh
  git -C "$repo" commit -qm change

  # Bare CI=true still selects the complete canonical inventory.
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --list-files) || fail "CI full list failed"
  assert_contains "$out" "bin/b.sh" "bare CI=true did not keep full canonical inventory"

  # Explicit --changed-base overrides CI=true to changed roots only.
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --list-files) \
    || fail "--changed-base list failed under CI=true"
  [ "$out" = "bin/a.sh" ] || fail "expected only bin/a.sh, got: $out"

  # --changed-base composes with --shard KofN and rejects invalid shard arguments.
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --shard 1of2 --list-files) \
    || fail "--changed-base --shard 1of2 failed"
  [ "$out" = "bin/a.sh" ] || fail "expected shard 1of2 to hold bin/a.sh, got: $out"
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --shard 2of2 --list-files) \
    || fail "--changed-base --shard 2of2 failed"
  [ -z "$out" ] || fail "expected shard 2of2 to hold no roots, got: $out"
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --shard 3of2 --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "--changed-base + --shard 3of2 should exit 2, got $rc"

  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "lint-pr workflow contract"
lint_pr = YAML.load_file(ARGV[0]).fetch("jobs").fetch("lint-pr")
strategy = lint_pr.fetch("strategy")
raise "lint-pr must set fail-fast: true so sibling shards do not delay cancel-on-failure" unless strategy["fail-fast"] == true
raise "lint-pr matrix must read pr-plan.outputs.lint_matrix" \
  unless strategy["matrix"].to_s.include?("needs.pr-plan.outputs.lint_matrix")
lint_step = lint_pr.fetch("steps").find { |s| s["run"].to_s.include?("bin/fm-lint.sh") } or raise "lint-pr step missing"
raise "lint-pr step must pass --shard matrix.spec" unless lint_step["run"].to_s.include?('--shard "${{ matrix.spec }}"')
cache_step = lint_pr.fetch("steps").find { |s| s.fetch("uses", "").start_with?("actions/cache@") } or raise "lint-pr cache step missing"
raise "lint-pr cache key must isolate by matrix.spec" unless cache_step.fetch("with").fetch("key").to_s.include?("${{ matrix.spec }}")
RUBY

  # Conflicting flags, leading-dash refs, and unresolvable refs fail closed with exit 2.
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --partition 1of3 --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "--changed-base + --partition should exit 2, got $rc"
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base --fork-point --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "leading-dash --changed-base should exit 2, got $rc"
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base refs/heads/does-not-exist --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "unresolvable --changed-base should exit 2, got $rc"

  # Full execution with --changed-base passes --base to fm-duration.py check-literals
  # even when no origin/main or main branch exists.
  git -C "$repo" checkout -q -b trunk
  git -C "$repo" branch -D main master >/dev/null 2>&1 || true
  printf '# doc-only change\n' > "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm doc-only
  out=$(FM_TOOLS_FILE="$tmp/fm-tools.tsv" FM_TOOLS_DIR="$tmp/tools" CI=true GITHUB_ACTIONS=true \
    "$repo/bin/fm-lint.sh" --changed-base HEAD^1 2>&1) \
    || fail "--changed-base zero-target run failed without main branch: $out"
  assert_contains "$out" "no changed lint targets" "zero-target --changed-base run did not report empty targets"
  pass "bin/fm-lint.sh --changed-base scopes CI PR runs while preserving default CI full inventory"
}

test_linux_runner_variables_and_fork_fallback() {
  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "ci.yml runs-on runner routing contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
pr_fast_linux = %w[lint-pr]
full_linux = %w[
  tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-parallel-3
  tests-portable-family-parallel tests-portable-serial tests-herdr
]
pinned_ubuntu = %w[pr-plan test-coverage invariants tests-timing-aggregate cancel-on-failure ci-gate tool-assets]
expected_all = (pr_fast_linux + full_linux + pinned_ubuntu + %w[full-matrix macos-stock-bash]).sort
raise "unaccounted jobs in runs-on check: #{(jobs.keys.sort - expected_all).inspect}" unless jobs.keys.sort == expected_all

eval_runs_on = lambda do |raw, ctx|
  s = raw.to_s.strip
  return s unless s.start_with?("${{") && s.end_with?("}}")
  expr = s[3..-3].strip
  token_val = lambda do |tok|
    tok = tok.strip
    return tok[1..-2] if (tok.start_with?("'") && tok.end_with?("'")) || (tok.start_with?('"') && tok.end_with?('"'))
    raise "unexpected runs-on context ref: #{tok}" unless ctx.key?(tok)
    ctx[tok]
  end
  truthy = lambda { |v| !(v.nil? || v == false || v == "") }
  eval_cmp = lambda do |part|
    part = part.strip
    if part.include?("!=")
      l, r = part.split("!=", 2)
      token_val.call(l).to_s != token_val.call(r).to_s
    elsif part.include?("==")
      l, r = part.split("==", 2)
      !token_val.call(l).nil? && token_val.call(l).to_s == token_val.call(r).to_s
    else
      token_val.call(part)
    end
  end
  while expr.match?(/\([^()]+\)/)
    expr = expr.sub(/\(([^()]+)\)/) do
      inner = Regexp.last_match(1)
      res = inner.split("||").reduce(false) do |acc, branch|
        truthy.call(acc) ? acc : eval_cmp.call(branch)
      end
      key = "__grp_#{ctx.length}"
      ctx[key] = res
      key
    end
  end
  result = nil
  expr.split("||").each do |and_chain|
    val = nil
    and_chain.split("&&").each_with_index do |atom, idx|
      cur = eval_cmp.call(atom)
      val = idx == 0 ? cur : (truthy.call(val) ? cur : val)
    end
    result = val
    break if truthy.call(val)
  end
  result.to_s
end

mk = lambda do |event, head_repo, full_var|
  {
    "github.event_name" => event,
    "github.repository" => "MrGTV-love/firstmate",
    "github.event.pull_request.head.repo.full_name" => head_repo,
    "vars.FM_LINUX_FULL_RUNNER" => full_var,
  }
end

scenarios = [
  ["same-repo PR with full runner unset (default split)", mk.call("pull_request", "MrGTV-love/firstmate", ""), "fm-linux", "ubuntu-latest"],
  ["same-repo PR with full runner set", mk.call("pull_request", "MrGTV-love/firstmate", "fm-full"), "fm-linux", "fm-full"],
  ["push with full runner unset", mk.call("push", nil, ""), "ubuntu-latest", "ubuntu-latest"],
  ["push with full runner set", mk.call("push", nil, "fm-full"), "ubuntu-latest", "fm-full"],
  ["workflow_dispatch with full runner set", mk.call("workflow_dispatch", nil, "fm-full"), "ubuntu-latest", "fm-full"],
  ["fork PR with full runner set", mk.call("pull_request", "outsider/firstmate", "fm-full"), "ubuntu-latest", "ubuntu-latest"],
  ["deleted-fork PR with full runner set", mk.call("pull_request", nil, "fm-full"), "ubuntu-latest", "ubuntu-latest"],
]

scenarios.each do |name, base_ctx, want_pr_fast, want_full|
  jobs.each do |job_name, job|
    if job_name == "full-matrix"
      %w[full ubuntu].each do |rc|
        actual = eval_runs_on.call(job.fetch("runs-on"), base_ctx.merge("matrix.runner_class" => rc))
        want = rc == "ubuntu" ? "ubuntu-latest" : want_full
        raise "#{name}: #{job_name} (#{rc}) resolved runs-on=#{actual.inspect}, expected #{want.inspect}" unless actual == want
      end
      next
    end
    actual = eval_runs_on.call(job.fetch("runs-on"), base_ctx.dup)
    want =
      if job_name == "macos-stock-bash"
        "macos-latest"
      elsif pinned_ubuntu.include?(job_name)
        "ubuntu-latest"
      elsif pr_fast_linux.include?(job_name)
        want_pr_fast
      else
        want_full
      end
    raise "#{name}: #{job_name} resolved runs-on=#{actual.inspect}, expected #{want.inspect}" unless actual == want
  end
end
RUBY
  pass "lint-pr routes same-repo PRs to literal fm-linux while full-matrix lanes honor FM_LINUX_FULL_RUNNER and fork PRs, gates, and cpu-pass stay on ubuntu-latest"
}

verify_pr_gate_workflow_contracts() {
  local tmp repo remote head_sha base_sha mid_sha
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-pr-gate-wf.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  remote="$tmp/origin.git"
  git init -q --bare "$remote"
  mkdir -p "$repo/ci"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name wf
  git -C "$repo" config user.email wf@example.invalid
  printf '1\n' > "$repo/f.txt"
  git -C "$repo" add f.txt && git -C "$repo" commit -q -m b0
  base_sha=$(git -C "$repo" rev-parse HEAD)
  printf '2\n' > "$repo/f.txt"
  git -C "$repo" commit -q -am c1
  mid_sha=$(git -C "$repo" rev-parse HEAD)
  printf '3\n' > "$repo/f.txt"
  git -C "$repo" commit -q -am c2
  head_sha=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" remote add origin "$remote"
  git -C "$repo" push -q origin main
  git -C "$remote" symbolic-ref HEAD refs/heads/main
  git clone -q --depth=2 --branch main "file://$remote" "$tmp/shallow"
  git -C "$tmp/shallow" checkout -q --detach "$head_sha"
  mkdir -p "$tmp/shallow/ci"
  printf 'import sys; sys.exit(0)\n' > "$tmp/shallow/ci/pr-gate.py"

  ruby -ryaml -ropen3 -rjson - "$PR_GATE_WORKFLOW" "$tmp/shallow" "$base_sha" "$mid_sha" "$head_sha" <<'RUBY' || fail "pr-gate.yml merge_group contract failed"
doc = YAML.safe_load(File.read(ARGV[0]), aliases: true)
shallow, base_sha, mid_sha, head_sha = ARGV[1..4]
raise "missing name PR Gate" unless doc["name"] == "PR Gate"
on_blk = doc.fetch("on", doc[true])
pr = on_blk.fetch("pull_request")
raise "pull_request must be a mapping" unless pr.is_a?(Hash)
raise "pull_request must run for all bases and paths" unless (pr.keys & %w[branches branches-ignore paths paths-ignore]).empty?
required_pr_types = %w[opened reopened synchronize ready_for_review edited]
missing_pr_types = required_pr_types - Array(pr["types"])
raise "pull_request missing event types: #{missing_pr_types.inspect}" unless missing_pr_types.empty?
raise "pull_request must not enable labeled" if Array(pr["types"]).include?("labeled")
mg = on_blk["merge_group"]
raise "missing merge_group: types: [checks_requested]" unless mg.is_a?(Hash) && Array(mg["types"]).include?("checks_requested")
raise "missing workflow_dispatch" unless on_blk.key?("workflow_dispatch")

eval_expr = lambda do |raw, ctx|
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/) do
    src, tokens, i = Regexp.last_match(1), [], 0
    while i < src.length
      case src[i]
      when /\s/ then i += 1
      when "(", ")" then tokens << src[i]; i += 1
      when "'" then j = src.index("'", i + 1) or raise("unterminated"); tokens << [:str, src[(i + 1)...j]]; i = j + 1
      else
        if %w[&& || == !=].include?(src[i, 2]) then tokens << src[i, 2]; i += 2
        elsif (m = src[i..].match(/\A[A-Za-z_][A-Za-z0-9_.]*/)) then tokens << [:id, m[0]]; i += m[0].length
        else raise "bad token: #{src[i..]}"
        end
      end
    end
    pos = 0; truthy = ->(v) { !(v.nil? || v == false || v == "" || v == 0) }; parse_or = nil
    parse_prim = lambda do
      t = tokens[pos]; pos += 1
      if t == "(" then v = parse_or.call; raise "expected )" unless tokens[pos] == ")"; pos += 1; v
      elsif t.is_a?(Array) && t[0] == :str then t[1]
      elsif t.is_a?(Array) && t[0] == :id then ctx.fetch(t[1], "")
      else raise "unexpected #{t.inspect}"
      end
    end
    parse_eq = lambda { l = parse_prim.call; while %w[== !=].include?(tokens[pos]); op = tokens[pos]; pos += 1; r = parse_prim.call; l = (op == "==" ? l.to_s == r.to_s : l.to_s != r.to_s); end; l }
    parse_and = lambda { l = parse_eq.call; while tokens[pos] == "&&"; pos += 1; r = parse_eq.call; l = truthy.call(l) ? r : false; end; l }
    parse_or = lambda { l = parse_and.call; while tokens[pos] == "||"; pos += 1; r = parse_and.call; l = truthy.call(l) ? l : r; end; l }
    v = parse_or.call; v == false ? "" : v.to_s
  end
end

conc = doc.fetch("concurrency")
cancel_expr = conc["cancel-in-progress"]
raise "cancel-in-progress must gate cosmetic edits" unless cancel_expr.is_a?(String) && cancel_expr.include?("github.event.action")
raise "a cosmetic edit must not cancel in-progress work" unless eval_expr.call(cancel_expr, {"github.event_name" => "pull_request", "github.event.action" => "edited"}) == ""
retarget = {"github.event_name" => "pull_request", "github.event.action" => "edited", "github.event.changes.base.ref.from" => "fm/parent"}
raise "a same-head retarget must supersede stale work" unless eval_expr.call(cancel_expr, retarget) == "true"
raise "a synchronize push must cancel stale work" unless eval_expr.call(cancel_expr, {"github.event_name" => "pull_request", "github.event.action" => "synchronize"}) == "true"
cg = conc.fetch("group")
raise "mg populated concurrency mismatch" unless eval_expr.call(cg, {"github.event_name" => "merge_group", "github.event.merge_group.head_sha" => "h1", "github.run_id" => "7", "github.ref" => "refs/heads/main"}) == "pr-gate-merge_group-h1"
raise "mg empty-head concurrency must use run_id not github.ref" unless eval_expr.call(cg, {"github.event_name" => "merge_group", "github.event.merge_group.head_sha" => "", "github.run_id" => "7", "github.ref" => "refs/heads/main"}) == "pr-gate-merge_group-7"
raise "pr concurrency mismatch" unless eval_expr.call(cg, {"github.event_name" => "pull_request", "github.event.pull_request.number" => "55", "github.ref" => "refs/pull/55/merge"}) == "pr-gate-pull_request-55"

jobs = doc.fetch("jobs")
%w[contracts-linux contracts-macos].each { |j| raise "#{j} must launch at t=0" if jobs.fetch(j)["needs"] && !Array(jobs.fetch(j)["needs"]).empty? }
gate_base = jobs.fetch("pr-gate").fetch("env", {}).fetch("EXPECTED_BASE")
raise "pr-gate EXPECTED_BASE on merge_group must use merge_group.base_sha" unless eval_expr.call(gate_base, {"github.event_name" => "merge_group", "github.event.merge_group.base_sha" => "b1", "needs.plan.outputs.base_sha" => "p1"}) == "b1"
raise "pr-gate EXPECTED_BASE empty merge_group must not fallback to plan" unless eval_expr.call(gate_base, {"github.event_name" => "merge_group", "github.event.merge_group.base_sha" => "", "needs.plan.outputs.base_sha" => "p1"}) == ""
raise "pr-gate EXPECTED_BASE on pull_request must use pull_request.base.sha" unless eval_expr.call(gate_base, {"github.event_name" => "pull_request", "github.event.pull_request.base.sha" => "prb", "github.event.merge_group.base_sha" => "", "needs.plan.outputs.base_sha" => "p1"}) == "prb"
raise "pr-gate EXPECTED_BASE on workflow_dispatch must use the plan" unless eval_expr.call(gate_base, {"github.event_name" => "workflow_dispatch", "github.event.pull_request.base.sha" => "", "github.event.merge_group.base_sha" => "", "needs.plan.outputs.base_sha" => "p1"}) == "p1"

%w[plan contracts-linux contracts-macos changed-linux changed-macos pr-gate].each do |jid|
  job = jobs.fetch(jid)
  steps = job.fetch("steps")
  hexpr = (job["env"] || {})["FM_CI_EXPECTED_HEAD"] || steps.find { |s| (s["env"] || {}).key?("FM_CI_EXPECTED_HEAD") }&.dig("env", "FM_CI_EXPECTED_HEAD")
  raise "#{jid} missing FM_CI_EXPECTED_HEAD" unless hexpr
  pbrexpr = (job["env"] || {})["PR_BASE_SHA"]
  raise "#{jid} missing PR_BASE_SHA" unless pbrexpr
  raise "#{jid} PR_BASE_SHA wrong on pull_request" unless eval_expr.call(pbrexpr, {"github.event_name" => "pull_request", "github.event.pull_request.base.sha" => "prb"}) == "prb"
  raise "#{jid} PR_BASE_SHA must be empty outside pull_request" unless eval_expr.call(pbrexpr, {"github.event_name" => "merge_group", "github.event.pull_request.base.sha" => ""}) == ""
  raise "#{jid} leaked github.sha on empty merge_group.head_sha" unless eval_expr.call(hexpr, {"github.event_name" => "merge_group", "github.event.merge_group.head_sha" => "", "github.sha" => "g1"}) == ""
  raise "#{jid} wrong mg head" unless eval_expr.call(hexpr, {"github.event_name" => "merge_group", "github.event.merge_group.head_sha" => "m1", "github.sha" => "g1"}) == "m1"
  raise "#{jid} wrong pr head" unless eval_expr.call(hexpr, {"github.event_name" => "pull_request", "github.event.pull_request.head.sha" => "p1", "github.sha" => "g1"}) == "p1"
  raise "#{jid} wrong wd head" unless eval_expr.call(hexpr, {"github.event_name" => "workflow_dispatch", "github.event.pull_request.head.sha" => "", "github.sha" => "g1"}) == "g1"

  sid_h = "mg_head_#{jid.tr('-', '_')}"
  sid_b = "mg_base_#{jid.tr('-', '_')}"
  sh = steps.find { |s| s["id"] == sid_h } or raise "#{jid} missing #{sid_h}"
  sb = steps.find { |s| s["id"] == sid_b } or raise "#{jid} missing #{sid_b}"
  gh_out = File.join(File.dirname(shallow), "gh_out_#{jid}")
  run_sh = lambda do |script, env|
    File.write(gh_out, "")
    out, st = Open3.capture2e({"GITHUB_OUTPUT" => gh_out}.merge(env), "bash", "-c", script, chdir: shallow)
    [st.success?, out, File.read(gh_out)]
  end
  ["", "  ", mid_sha].each do |bad_h|
    ok, _, _ = run_sh.call(sh["run"], {"GITHUB_EVENT_NAME" => "merge_group", "FM_CI_EXPECTED_HEAD" => bad_h})
    raise "#{sid_h} passed bad head #{bad_h.inspect}" if ok
  end
  ok_h, _, _ = run_sh.call(sh["run"], {"GITHUB_EVENT_NAME" => "merge_group", "FM_CI_EXPECTED_HEAD" => head_sha})
  raise "#{sid_h} failed valid head" unless ok_h
  ["", "  "].each do |bad_b|
    ok, _, gh = run_sh.call(sb["run"], {"GITHUB_EVENT_NAME" => "merge_group", "MERGE_GROUP_BASE_SHA" => bad_b, "EXPECTED_BASE" => bad_b})
    raise "#{sid_b} passed empty base #{bad_b.inspect}" if ok || gh.include?("base_sha=")
  end
  ok_b, out_b, gh_b = run_sh.call(sb["run"], {"GITHUB_EVENT_NAME" => "merge_group", "MERGE_GROUP_BASE_SHA" => base_sha, "EXPECTED_BASE" => base_sha})
  raise "#{sid_b} failed valid ancestor/fetch (#{out_b})" unless ok_b && gh_b.include?("base_sha=#{base_sha}")
  ok_pr, _, gh_pr = run_sh.call(sb["run"], {"GITHUB_EVENT_NAME" => "pull_request", "MERGE_GROUP_BASE_SHA" => "", "PR_BASE_SHA" => mid_sha, "EXPECTED_BASE" => mid_sha})
  raise "#{sid_b} did not use the explicit pull_request.base.sha" unless ok_pr && gh_pr.include?("base_sha=#{mid_sha}")
  bad_pr, _, bad_pr_out = run_sh.call(sb["run"], {"GITHUB_EVENT_NAME" => "pull_request", "MERGE_GROUP_BASE_SHA" => "", "PR_BASE_SHA" => "", "EXPECTED_BASE" => mid_sha})
  raise "#{sid_b} allowed an empty pull_request.base.sha" if bad_pr || bad_pr_out.include?("base_sha=")
  if jid == "pr-gate"
    agg = steps.find { |s| s["run"].to_s.include?("aggregate") } or raise "missing aggregate step"
    %w[FM_EVENT_NAME FM_PR_NUMBER FM_REPOSITORY_ID FM_BASE_REF FM_RUN_ID FM_RUN_ATTEMPT FM_EXPECTED_HEAD_COMMIT].each do |field|
      raise "missing aggregate env #{field}" unless (agg["env"] || {}).key?(field)
    end
    %w[--event-name --pr-number --repository-id --base-ref --run-id --run-attempt --expected-head-commit].each do |flag|
      raise "missing aggregate #{flag}" unless agg["run"].to_s.include?(flag)
    end
    ok_ag, _, _ = run_sh.call(agg["run"], {"GITHUB_EVENT_NAME" => "merge_group", "EXPECTED_BASE" => "", "EXPECTED_TREE" => "", "FM_CI_EXPECTED_HEAD" => head_sha, "RUNNER_TEMP" => File.dirname(shallow), "GITHUB_STEP_SUMMARY" => File.join(File.dirname(shallow), "summary.md"), "GITHUB_REPOSITORY" => "x/y", "GITHUB_RUN_ID" => "1", "GITHUB_RUN_ATTEMPT" => "1", "NEEDS_JSON" => "{}"})
    raise "pr-gate aggregate step did not fail closed on empty EXPECTED_BASE" if ok_ag
  else
    raise "#{jid} must bind --base from steps.#{sid_b}.outputs.base_sha" unless steps.any? { |s| s["run"].to_s.include?("steps.#{sid_b}.outputs.base_sha") }
  end
end
RUBY
  pass "pr-gate.yml merge_group triggers, concurrency, head/base bindings, B_k fetch, and 6-job prechecks pass"
}

test_pr_gate_workflow_contracts() {
  verify_pr_gate_workflow_contracts
}

fm_test_run_cases \
  test_ci_matrices_match_executable_partitions \
  test_pr_scope_job_predicates_and_ci_gate \
  test_pr_plan_scope_on_fixture_merges \
  test_only_file_filters_lanes_to_the_listed_tests \
  test_lane_jobs_filter_to_the_selection_on_a_narrow_plan \
  test_family_parallel_shards_are_family_pure \
  test_lint_changed_base_overrides_ci_full_inventory \
  test_pr_pushes_supersede_within_one_pr \
  test_separate_prs_do_not_cancel_each_other \
  test_main_pushes_coalesce_to_single_live_run \
  test_main_push_respects_24_slot_cap \
  test_every_job_has_a_finite_timeout \
  test_every_job_belongs_to_exactly_one_timeout_tier \
  test_fast_tier_shares_one_short_tripwire \
  test_normal_tier_shares_one_budget \
  test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop \
  test_parallel_lanes_pass_the_modeled_job_count \
  test_linux_runner_variables_and_fork_fallback \
  test_pr_gate_workflow_contracts \
  -- "$@"
