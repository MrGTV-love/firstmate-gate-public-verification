#!/usr/bin/env bash
# Contract test for the pull-request cancel job in .github/workflows/ci.yml.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"

assert_present "$CI_WORKFLOW" ".github/workflows/ci.yml is missing"
command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .github/workflows/ci.yml as YAML"

# A pull request run stops spending runners once it is red, without ever cutting
# short the planner or a cheap check, and main pushes keep every result.
# The real cancel step runs against a fake gh that serves API-shaped job pages
# through the step's own --jq filter and records every call it receives.
test_pr_run_cancels_on_first_required_failure() {
  ruby -ryaml -rjson -ropen3 -rtmpdir - "$CI_WORKFLOW" <<'RUBY' || fail "PR cancel-on-first-failure contract"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
cancel = jobs.fetch("cancel-on-failure")

# Only the cancel job may hold actions: write.
raise "workflow permissions must stay read-only, got #{doc["permissions"].inspect}" unless doc.fetch("permissions") == {"contents" => "read"}
raise "the cancel job must hold exactly actions: write, got #{cancel["permissions"].inspect}" \
  unless cancel["permissions"] == {"actions" => "write"}
writers = jobs.select { |name, job| name != "cancel-on-failure" && job["permissions"].to_s.include?("write") }.keys
raise "only the cancel job may hold a write token, also: #{writers.inspect}" unless writers.empty?

# The cancel job can start only after the planner and every cheap check have
# reported, and it waits for no behavior job it is meant to cancel.
waits_for = lambda { |job| Array(jobs.fetch(job)["needs"]).flat_map { |n| [n] + waits_for.call(n) }.uniq }
cheap = %w[pr-plan lint-pr test-coverage invariants]
early = cheap - waits_for.call("cancel-on-failure")
raise "a behavior failure could cancel #{early.inspect}: the cancel job can start before they report" unless early.empty?
behavior = Array(jobs.fetch("ci-gate")["needs"]) - cheap - %w[tests-timing-aggregate]
blocked = behavior & waits_for.call("cancel-on-failure")
raise "the cancel job waits for #{blocked.inspect}, so it can never cancel them" unless blocked.empty?

# Behavior matrices stop their other shards on a pull request's first failure;
# main pushes keep every shard, and lint never cancels another partition.
fail_fast = lambda do |job, event|
  value = jobs.fetch(job).fetch("strategy").fetch("fail-fast", true)
  next value if value == true || value == false
  expr = value.to_s.strip
  raise "#{job} fail-fast is not one expression: #{value.inspect}" unless expr.start_with?("${{") && expr.end_with?("}}")
  expr = expr[3..-3].gsub("github.event_name", JSON.generate(event))
  raise "#{job} fail-fast has an unmodeled token: #{value.inspect}" unless expr.gsub(/"[^"]*"|'[^']*'|==|!=|\s/, "").empty?
  eval(expr) # The fixture resolves a workflow expression, not shell source.
end
%w[tests-portable-serial tests-portable-family-parallel tests-herdr full-matrix].each do |job|
  %w[push workflow_dispatch].each do |event|
    raise "#{job} must report every shard on #{event}" unless fail_fast.call(job, event) == false
  end
  raise "#{job} must stop its other shards on a pull request's first failure" unless fail_fast.call(job, "pull_request") == true
end

steps = cancel.fetch("steps")
raise "the cancel job must be one run step that checks out nothing" unless steps.length == 1 && steps.first.key?("run")
step = steps.first
# The job watches until every other job ends, so its timeout is only an outer
# cap: GitHub's hosted maximum, above every other job's own timeout.
others = jobs.reject { |name, _| name == "cancel-on-failure" }.map { |_, j| Integer(j.fetch("timeout-minutes")) }
raise "the cancel job must be capped at the 360-minute hosted maximum" unless cancel.fetch("timeout-minutes") == 360
raise "the cancel job's cap must exceed every other job's timeout" unless others.max < 360
herdr_limit = Integer(jobs.fetch("tests-herdr").fetch("timeout-minutes")) * 60

gate_name = jobs.fetch("ci-gate").fetch("name")
self_name = cancel.fetch("name")
aggregate_name = jobs.fetch("tests-timing-aggregate").fetch("name")
job = lambda { |name, status, conclusion = nil| {"name" => name, "status" => status, "conclusion" => conclusion} }
done = lambda { |name, conclusion = "success"| job.call(name, "completed", conclusion) }
cheap_done = ["Plan PR gate", "Lint 1", "Lint 2", "Lint 3", "Test coverage guard", "Repo invariants"].map { |n| done.call(n) } +
             [done.call("Lint (PR changed)", "skipped"), done.call("Behavior tests (PR changed)", "skipped")]
watching = job.call(self_name, "in_progress")
serial_failed = cheap_done + [watching, done.call("Behavior portable serial 3", "failure"),
                              job.call("Behavior portable serial 1", "in_progress"),
                              job.call("Behavior portable family-parallel 2", "queued")]
all_running = cheap_done + [watching, job.call("Behavior portable serial 3", "in_progress"),
                            job.call("Behavior portable serial 1", "in_progress")]
cancel_call = "api -X POST repos/MrGTV-love/firstmate/actions/runs/4242/cancel"

herdr_running = cheap_done + [watching, job.call("Behavior tests (Herdr 1)", "in_progress"), job.call("Behavior portable serial 1", "in_progress")]
herdr_failed = cheap_done + [watching, done.call("Behavior tests (Herdr 1)", "failure"), job.call("Behavior portable serial 1", "in_progress")]

# label => [job pages served in order (nil = a failed read), seconds already spent watching,
#           cancel exit status, expected cancel calls, expected job-list reads]
cases = {
  "a failed serial shard while other shards run" => [[serial_failed], 0, 0, 1, 1],
  "a timed-out shard while other shards run" =>
    [[cheap_done + [watching, done.call("Behavior tests (Herdr 2)", "timed_out"), job.call("Behavior tests (Herdr 1)", "in_progress")]], 0, 0, 1, 1],
  "a job cancelled by its own timeout while others run" =>
    [[cheap_done + [watching, done.call("Behavior tests (Herdr 2)", "cancelled"), job.call("Behavior tests (Herdr 1)", "in_progress")]], 0, 0, 1, 1],
  "shards still running, then one fails" => [[all_running, serial_failed], 0, 0, 1, 2],
  "a failed job-list read, then a failure" => [[nil, serial_failed], 0, 0, 1, 2],
  "a refused cancel leaves the job green" => [[serial_failed], 0, 1, 1, 1],
  "every job finished green" =>
    [[cheap_done + [watching, done.call("Behavior portable serial 3"), job.call(aggregate_name, "in_progress")]], 0, 0, 0, 1],
  "the timing aggregate failing while a lane still runs" =>
    [[cheap_done + [watching, done.call(aggregate_name, "failure"), job.call("Behavior tests (Herdr 1)", "in_progress")]], 0, 0, 1, 1],
  "a failure with only the gate left" =>
    [[cheap_done + [watching, done.call("Behavior portable serial 3", "failure"), job.call(gate_name, "queued")]], 0, 0, 0, 1],
  "a hung Herdr job failing past minute 112" => [[herdr_running, herdr_failed], herdr_limit - 480, 0, 1, 2],
  "a Herdr job started 10 minutes late failing near its own limit" =>
    [[herdr_running, herdr_failed], 600 + herdr_limit - 120, 0, 1, 2],
  "job-list reads failing every time" => [[nil], 0, 0, 0, 5],
}

fake_gh = <<~'SH'
  #!/usr/bin/env bash
  set -u
  dir=$FAKE_GH_DIR
  printf '%s\n' "$*" >>"$dir/calls"
  method=GET filter=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -X) method=$2; shift 2 ;;
      --jq) filter=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  [ "$method" = GET ] || exit "$(cat "$dir/cancel-status")"
  read=$(($(cat "$dir/reads") + 1))
  echo "$read" >"$dir/reads"
  page=$dir/page.$read
  [ -e "$page" ] || exit 1
  [ -s "$page" ] || exit 1
  jq -r "$filter" "$page"
SH

cases.each do |label, (pages, started, cancel_status, want_cancels, want_reads)|
  Dir.mktmpdir("fm-cancel-on-failure") do |dir|
    File.write(File.join(dir, "gh"), fake_gh)
    File.chmod(0o755, File.join(dir, "gh"))
    File.write(File.join(dir, "reads"), "0")
    File.write(File.join(dir, "calls"), "")
    File.write(File.join(dir, "cancel-status"), cancel_status.to_s)
    pages.each_with_index do |page, i|
      File.write(File.join(dir, "page.#{i + 1}"), page ? JSON.generate("total_count" => page.length, "jobs" => page) : "")
    end
    env = step.fetch("env").transform_values(&:to_s).merge(
      "GH_TOKEN" => "fixture", "POLL_SECONDS" => "0", "FAKE_GH_DIR" => dir, "PATH" => "#{dir}:#{ENV.fetch("PATH")}",
      "GITHUB_REPOSITORY" => "MrGTV-love/firstmate", "GITHUB_RUN_ID" => "4242", "GITHUB_RUN_ATTEMPT" => "2"
    )
    # Setting bash's SECONDS starts the real step as if it had already watched that long.
    out, status = Open3.capture2e(env, "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", "SECONDS=#{started}\n#{step.fetch("run")}")
    calls = File.read(File.join(dir, "calls")).lines.map(&:strip)
    reads = calls.reject { |c| c.include?("-X POST") }
    cancels = calls.select { |c| c.include?("-X POST") }
    raise "#{label}: the cancel step failed (#{status.exitstatus}), so the job would show red:\n#{out}" unless status.success?
    raise "#{label}: read the jobs of another run or attempt: #{reads.inspect}" \
      unless reads.all? { |c| c.include?("repos/MrGTV-love/firstmate/actions/runs/4242/attempts/2/jobs") }
    raise "#{label}: expected #{want_cancels} cancel call(s) for this run, got #{cancels.inspect}\n#{out}" \
      unless cancels.length == want_cancels && cancels.all? { |c| c == cancel_call }
    raise "#{label}: expected #{want_reads} job-list read(s), got #{reads.length}\n#{out}" unless reads.length == want_reads
  end
end
RUBY
  pass "a same-repository PR run cancels on its first failure after the cheap checks report, and main keeps every result"
}

test_pr_run_cancels_on_first_required_failure
