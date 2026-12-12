#!/usr/bin/env bash
# Parity guard for firstmate's shell-lint definition.
#
# bin/fm-lint.sh is the single owner invoked by CI
# (.github/workflows/ci.yml) and by the pre-push gate (.no-mistakes.yaml
# commands.lint). CI and the local gate deliberately select different roots;
# bin/fm-lint.sh owns their analysis modes, memory fallback, configuration,
# and tool versions.
# Regression origin: with no commands.lint configured, the local no-mistakes
# lint step never ran the deterministic shell lint, so PRs passed local
# validation yet failed CI on info/warning findings such as SC2015, SC1007, and
# SC2034. A second axis was tool-version skew: CI's ShellCheck floated with the
# runner image and still emitted SC2015, which ShellCheck retired in 0.11.0.
# The groups that source this file read globals and fixture constants it
# assigns, so they read as "unused" here.
# shellcheck disable=SC2034
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LINT="$ROOT/bin/fm-lint.sh"
# The pinned version, read from the registry, the one place it is written.
REQUIRED=$("$ROOT/bin/fm-tool.sh" version shellcheck)
# shellcheck source=bin/fm-tools-lib.sh
. "$ROOT/bin/fm-tools-lib.sh"
# The operator's tool-cache override, restored before every case so a fake
# registered by one case never reaches the next.
FM_LINT_OUTER_TOOLS_DIR=${FM_TOOLS_DIR-}
FM_LINT_OUTER_TOOLS_DIR_SET=${FM_TOOLS_DIR+1}
# Ordinary regressions must not read or populate the operator's shared cache.
export FM_LINT_CACHE_DIR=off
# Nor may they queue on the operator's shared host-wide ShellCheck slots.
export FM_LINT_SLOT_DIR=off
# A cold lint root takes a CPU pass: these regressions use a private pool and
# never inherit an outer runner's pass count, which would cut their --jobs.
unset FM_CPU_PASS_HELD
FM_CPU_POOL_DIR=$(fm_test_tmproot fm-lint-pool)
export FM_CPU_POOL_DIR

fm_install_stub_sleep() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# True when the pinned ShellCheck resolves (installing it if needed), so the
# lint-running tests below run the build CI runs. Offline local runs without a
# cached copy skip; CI never does: there an unresolvable pin fails the case.
pinned_ready() {
  fm_lint_real_tool shellcheck >/dev/null 2>&1 && return 0
  if [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; then
    fail "pinned ShellCheck $REQUIRED could not be resolved; CI must not skip real-linter coverage"
  fi
  return 1
}

# fm_lint_register_fake <id> <executable>: make lint resolve tool <id> to a copy
# of <executable> for the rest of this case, through a private copy of the
# registry whose binary digest for this platform is the fake's. Lint never takes
# a tool from PATH, so this is the only way a fake reaches it.
fm_lint_register_fake() {
  local id=$1 fake=$2 root
  root=${FM_LINT_FAKE_TOOLS:-}
  if [ -z "$root" ]; then
    root=$(fm_test_tmproot fm-lint-fake-tools)
    cp "$ROOT/bin/fm-tools.tsv" "$root/fm-tools.tsv"
    FM_LINT_FAKE_TOOLS=$root
    fm_lint_seed_real_tools "$root/cache" "$id"
  fi
  "$ROOT/tests/fm-tool-fake-fixture.sh" "$root/fm-tools.tsv" "$root/fm-tools.tsv" "$root/cache" "$id" "$fake" >/dev/null \
    || fail "could not register the fake $id"
  export FM_TOOLS_FILE="$root/fm-tools.tsv" FM_TOOLS_DIR="$root/cache"
}

# fm_lint_seed_real_tools <cache> <faked-id>: copy every other pinned tool's
# already-verified binary from the real cache into a fake's private cache, so
# faking ShellCheck leaves a warm actionlint resolvable offline. Seeding never
# downloads; a tool absent from the real cache is installed by lint on demand.
fm_lint_seed_real_tools() {
  local cache=$1 faked=$2 other
  for other in $(fm_tool_ids exact); do
    [ "$other" != "$faked" ] || continue
    (
      fm_test_before_case
      real=$(fm_tool_cache_path "$other") || exit 0
      [ -e "$real" ] && fm_tool_validate "$other" "$real" >/dev/null 2>&1 || exit 0
      rel=${real#"$(fm_tools_dir)"/}
      umask 022
      mkdir -p "$cache/$(dirname "$rel")" && cp "$real" "$cache/$rel"
    )
  done
}

# fm_lint_real_tool <id>: the verified pinned binary from the real registry and
# the operator's cache, even after this case registered a fake.
fm_lint_real_tool() {
  ( fm_test_before_case; "$ROOT/bin/fm-tool.sh" path "$1" )
}

fm_test_before_case() {
  unset FM_TOOLS_FILE FM_LINT_FAKE_TOOLS
  if [ -n "$FM_LINT_OUTER_TOOLS_DIR_SET" ]; then
    export FM_TOOLS_DIR="$FM_LINT_OUTER_TOOLS_DIR"
  else
    unset FM_TOOLS_DIR
  fi
}

# fm_lint_stub_git <fakebin-dir>: install a git stub for the changed-file mode
# tests below. Its answers are driven by env vars the caller sets before
# invoking fm-lint.sh, so those tests can steer git state without depending on
# this worktree's actual branch, remotes, or history:
#   FM_TEST_GIT_INSIDE_WORKTREE  1 (default) or 0
#   FM_TEST_GIT_BRANCH           branch name for `rev-parse --abbrev-ref HEAD`
#   FM_TEST_GIT_HAS_ORIGIN_MAIN  1 (default) or 0
#   FM_TEST_GIT_HAS_MAIN         1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE_OK    1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE       merge-base value to print when OK
#   FM_TEST_GIT_DIFF_FILE        path to a file of NUL-separated changed paths
fm_lint_stub_git() {
  local fakebin=$1
  FM_TEST_REAL_GIT_BIN=$(command -v git)
  export FM_TEST_REAL_GIT_BIN
  cat > "$fakebin/git" <<'SH'
#!/usr/bin/env bash
# Literal-baseline reads are real repository reads, not selection fixtures.
[ "${1:-}" != -C ] || exec "$FM_TEST_REAL_GIT_BIN" "$@"
case "$*" in
  "rev-parse --is-inside-work-tree")
    [ "${FM_TEST_GIT_INSIDE_WORKTREE:-1}" = 1 ] || exit 1
    printf 'true\n'
    exit 0
    ;;
  "rev-parse --abbrev-ref HEAD")
    printf '%s\n' "${FM_TEST_GIT_BRANCH:-feature}"
    exit 0
    ;;
  "rev-parse --verify -q origin/main")
    [ "${FM_TEST_GIT_HAS_ORIGIN_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "rev-parse --verify -q main")
    [ "${FM_TEST_GIT_HAS_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "merge-base "*)
    if [ "${FM_TEST_GIT_MERGE_BASE_OK:-1}" = 1 ]; then
      printf '%s\n' "${FM_TEST_GIT_MERGE_BASE:-fakebase123}"
      exit 0
    fi
    exit 1
    ;;
  "diff --name-only --no-renames -z "*)
    if [ -n "${FM_TEST_GIT_DIFF_FILE:-}" ] && [ -f "$FM_TEST_GIT_DIFF_FILE" ]; then
      cat "$FM_TEST_GIT_DIFF_FILE"
    fi
    exit 0
    ;;
  "ls-files --others --exclude-standard -z")
    [ -z "${FM_TEST_GIT_UNTRACKED_FILE:-}" ] || cat "$FM_TEST_GIT_UNTRACKED_FILE"
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/git"
}

# fm_lint_write_diff_file <file> <path>...: writes NUL-separated changed paths
# in the shape `git diff --name-only -z` produces, for FM_TEST_GIT_DIFF_FILE.
fm_lint_write_diff_file() {
  local file=$1
  shift
  printf '%s\0' "$@" > "$file"
}

# fm_lint_stub_shellcheck <fakebin-dir> <log-file>: install a ShellCheck stub
# that answers --version with the pinned version and otherwise logs the file
# roots it was asked to check (one per line) instead of actually analyzing
# them, so changed-file mode tests can assert exactly which files fm-lint.sh
# selected without depending on real ShellCheck findings. When
# FM_TEST_MODE_LOG is set, it records the effective analysis mode, treating
# ShellCheck's default as full analysis. When FM_TEST_FLAG_LOG is set, it
# records whether --external-sources was passed and the --exclude value.
fm_lint_stub_shellcheck() {
  local fakebin=$1 log=$2
  : > "$log"
  cat > "$fakebin/shellcheck" <<SH
#!/usr/bin/env bash
mode=on
follow=no
exclude=none
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do
  case "\$1" in
    --extended-analysis=false) mode=off ;;
    --extended-analysis=local) mode=local ;;
    --external-sources) follow=yes ;;
    --exclude=*) exclude=\${1#--exclude=} ;;
    --exclude)
      shift
      exclude=\${1:-none}
      ;;
  esac
  shift
done
if [ -n "\${FM_TEST_MODE_LOG:-}" ]; then
  printf '%s\n' "\$mode" >> "\$FM_TEST_MODE_LOG"
fi
if [ -n "\${FM_TEST_FLAG_LOG:-}" ]; then
  printf 'external-sources=%s\nexclude=%s\n' "\$follow" "\$exclude" >> "\$FM_TEST_FLAG_LOG"
fi
[ "\$#" -eq 0 ] || shift
printf '%s\n' "\$@" >> "$log"
exit 0
SH
  chmod +x "$fakebin/shellcheck"
  fm_lint_register_fake shellcheck "$fakebin/shellcheck"
}

# fm_lint_bounds_supported: the platform pair the bounded per-root envelope
# needs - a watchdog mechanism and an enforceable address-space limit. macOS
# rejects ulimit -v, so bounded-mode tests run there only when this is true.
fm_lint_bounds_supported() {
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || return 1
  ( ulimit -v 65536 ) 2>/dev/null || return 1
  command -v perl >/dev/null 2>&1 \
    || command -v timeout >/dev/null 2>&1 \
    || command -v gtimeout >/dev/null 2>&1 || return 1
  return 0
}

# fm_lint_stub_reactive_shellcheck <fakebin-dir>: a ShellCheck stub whose
# behavior is steered by the basename of the root it is asked to analyze, so
# bounded-execution tests can mix a hang, a memory-limit death, and clean
# roots in one run. A *blocker* root spawns a tracked child (pid written to
# FM_TEST_CHILD_PID), records its own pid on FM_TEST_STUB_PID, and then blocks;
# a *hoarder* root runs a perl allocator that grows to 512 MiB and fails only
# when perl itself reports that the allocation was refused, forwarding perl's
# own error and exiting with GHC's heap-exhaustion status 251, as ShellCheck
# does when its runtime is refused memory; an allocation that succeeds falls
# through like any other root.
# Anything else records its path on FM_TEST_STUB_LOG and exits cleanly.
fm_lint_stub_reactive_shellcheck() {
  local fakebin=$1
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
target=${!#}
case "$target" in
  *blocker*)
    sleep "${FM_TEST_BLOCK_SECS:-300}" &
    printf '%s\n' "$!" > "${FM_TEST_CHILD_PID:-/dev/null}"
    printf '%s\n' "$$" > "${FM_TEST_STUB_PID:-/dev/null}"
    exec sleep "${FM_TEST_BLOCK_SECS:-300}"
    ;;
  *hoarder*)
    alloc_rc=0
    alloc_err=$(perl -e 'my $s = ""; for (1..512) { $s .= "x" x 1048576 }' 2>&1 >/dev/null) \
      || alloc_rc=$?
    if [ "$alloc_rc" -ne 0 ]; then
      printf '%s\n' "$alloc_err" >&2
      case "$alloc_err" in
        *"Out of memory"*) exit 251 ;;
      esac
      exit "$alloc_rc"
    fi
    ;;
  *oom-exit1*)
    printf 'shellcheck: malloc: resource exhausted (out of memory)\n' >&2
    exit 1
    ;;
  *oom-perl*)
    printf 'Out of memory!\n' >&2
    exit 1
    ;;
  *oom-heap*)
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
    ;;
  *oom-kill*)
    printf 'shellcheck: out of memory (requested 1048576 bytes)\n' >&2
    kill -KILL "$$"
    ;;
  *oom-text-findings*)
    printf '\nIn %s line 2:\nshellcheck: out of memory $x\n                          ^-- SC2086 (info): Double quote to prevent globbing and word splitting.\n' "$target"
    exit 1
    ;;
esac
printf '%s\n' "$target" >> "${FM_TEST_STUB_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/shellcheck"
  fm_lint_register_fake shellcheck "$fakebin/shellcheck"
}

fm_lint_assert_flag_log() {
  local flag_log=$1 expected_follow=$2 expected_exclude=$3
  [ -s "$flag_log" ] || fail "ShellCheck was not invoked; flag log is empty"
  awk -v follow="$expected_follow" -v exclude="$expected_exclude" '
    BEGIN { bad=0; saw=0 }
    /^external-sources=/ { saw=1; if ($0 != "external-sources=" follow) bad=1 }
    /^exclude=/ { if ($0 != "exclude=" exclude) bad=1 }
    END { exit (saw && !bad) ? 0 : 1 }
  ' "$flag_log" \
    || fail "ShellCheck flags were not external-sources=$expected_follow exclude=$expected_exclude"$'\n'"$(cat "$flag_log")"
}

# Counted design comparison (architectural requirements, not timing estimates):
# Design                              Host bound  Lone workers  New daemons  Stale-slot cleanup
# A per-run only                           0           2             0                0
# B FM_LINT_JOBS=1 default                  0           1             0                0
# C bash mkdir slot dirs                   1           2             0                1
# D central lint daemon                    1           2             1                0
# E flock slot pool in the Perl helper     1           2             0                0 (chosen)
# E supplies a host bound without a daemon or stale-lock reclamation protocol.
# Supplied paired reproduction: identical workloads of six roots per run,
# --jobs 2, gate disabled with FM_LINT_SLOT_DIR=off versus enabled with cap 3.
# Concurrent runs:                    1     4     8    16
# Peak live ShellCheck, disabled:     2     8    16    32 (2 x runs)
# Peak live ShellCheck, enabled:      2     3     3     3 (min(2 x runs, cap))
# A lone run still peaks at two; fleet-day measurements remain out of scope.
#
fm_lint_stub_counting_shellcheck() {
  local fakebin=$1 activity=$2 peak=$3 real_perl
  real_perl=$(command -v perl)
  mkdir -p "$activity"
  : > "$peak"
  cat > "$fakebin/shellcheck" <<PL
#!/usr/bin/env perl
use strict;
use warnings;
use Fcntl qw(:flock);
use Time::HiRes qw(time sleep);
open(my \$lock, '>>', "$peak.lock") or die "\$!";
flock(\$lock, LOCK_EX) or die "\$!";
open(my \$active, '>', "$activity/\$\$") or die "\$!";
close \$active;
my @active = glob "$activity/*";
open(my \$peak, '>>', "$peak") or die "\$!";
print {\$peak} scalar(@active), "\n";
close \$peak;
close \$lock;
my \$deadline = time() + 90;
while (\$ENV{FM_LINT_COUNT_HOLD} && !-e "$peak.release") {
    if (time() > \$deadline) { unlink "$activity/\$\$"; exit 1; }
    sleep 0.01;
}
unlink "$activity/\$\$";
exit 0;
PL
  chmod +x "$fakebin/shellcheck"
  cat > "$fakebin/perl" <<PL
#!$real_perl
use strict;
use warnings;
use Time::HiRes qw(time sleep);
if (\$ENV{FM_LINT_COUNT_HOLD} && (\$ARGV[0] // '') =~ m{/fm-lint-cache[.]pl\\z}
    && ((\$ARGV[1] // '') eq 'gate'
        || ((\$ARGV[1] // '') eq 'check' && (\$ENV{FM_LINT_INTERNAL_SLOT_DIR} // 'off') eq 'off'))) {
    my \$dir = \$ENV{FM_LINT_COUNT_READY_DIR};
    open(my \$ready, '>', "\$dir/ready.\$\$") or die "\$!";
    close \$ready;
    my \$deadline = time() + 30;
    until (-e "\$dir/start") {
        die "contender start deadline exceeded\\n" if time() > \$deadline;
        sleep 0.01;
    }
    open(my \$attempt, '>', "\$dir/attempt.\$\$") or die "\$!";
    close \$attempt;
}
exec "$real_perl", @ARGV or die "exec perl: \$!";
PL
  chmod +x "$fakebin/perl"
  fm_lint_register_fake shellcheck "$fakebin/shellcheck"
}

# fm_lint_pool_sized_bin <dir>: a python3 stand-in that reports FM_LINT_TEST_POOL_CPUS as
# the CPU count to bin/fm-cpu-pass.py alone (the technique of tests/fm-cpu-pass.test.sh).
# The pool takes its size from the host's CPU count, so a host-slot test that needs every
# contender to reach the slot gate sizes the pool for its contenders instead of trusting
# the machine it runs on. Every contender still takes a real pass from the private pool.
fm_lint_pool_sized_bin() {  # <dir>
  local real_python
  real_python=$(python3 -c 'import sys; print(sys.executable)') || return 1
  mkdir -p "$1"
  {
    printf '#!%s\n' "$real_python"
    cat <<'PY'
import os, runpy, sys
if len(sys.argv) > 1 and os.path.basename(sys.argv[1]) == "fm-cpu-pass.py":
    if os.environ.get("FM_LINT_TEST_POOL_CPUS"):
        os.cpu_count = lambda: int(os.environ["FM_LINT_TEST_POOL_CPUS"])
    sys.argv = sys.argv[1:]
    runpy.run_path(sys.argv[0], run_name="__main__")
else:
    os.execv(sys.executable, [sys.executable] + sys.argv[1:])
PY
  } > "$1/python3"
  chmod +x "$1/python3"
}

fm_lint_concurrent_runs() {
  local runs=$1 tmp=$2 fakebin=$3 expected=$4 run pid rc=0 ready_rc=0
  local -a pids roots
  roots=("$tmp/a.sh" "$tmp/b.sh" "$tmp/c.sh" "$tmp/d.sh")
  rm -f "$tmp/peak.release"
  rm -rf "$tmp/contenders" "$tmp/pool"
  mkdir -p "$tmp/contenders"
  fm_lint_pool_sized_bin "$tmp/pool-bin" || fail "no python3 to size the CPU pass pool for the concurrent runs"
  for run in $(seq 1 "$runs"); do
    # Two ShellCheck workers per run: a pool of that many passes never binds before the slot gate.
    FM_LINT_TEST_POOL_CPUS=$((2 * runs)) FM_CPU_POOL_DIR="$tmp/pool" \
      FM_LINT_COUNT_HOLD=1 FM_LINT_COUNT_READY_DIR="$tmp/contenders" \
      PATH="$fakebin:$tmp/pool-bin:$PATH" "$LINT" --jobs 2 "${roots[@]}" > "$tmp/run.$run.out" 2>&1 &
    pids+=("$!")
  done
  perl - "$tmp/peak" "$expected" "$tmp/contenders" "$((2 * runs))" <<'PL' || ready_rc=$?
use Time::HiRes qw(time sleep);
my ($peak, $expected, $dir, $contenders) = @ARGV;
my $deadline = time() + 30;
while (1) {
    my @ready = glob "$dir/ready.*";
    last if @ready >= $contenders;
    die "contender readiness deadline exceeded\n" if time() > $deadline;
    sleep 0.01;
}
open(my $start, '>', "$dir/start") or die "$!";
close $start;
$deadline = time() + 30;
while (1) {
    my @attempts = glob "$dir/attempt.*";
    last if @attempts >= $contenders;
    die "contender admission attempt deadline exceeded\n" if time() > $deadline;
    sleep 0.01;
}
$deadline = time() + 30;
while (1) {
    open(my $fh, '<', $peak) or die "$!";
    my @counts = <$fh>;
    close $fh;
    last if grep { /\A[0-9]+\n\z/ && $_ >= $expected } @counts;
    die "concurrent admission deadline exceeded\n" if time() > $deadline;
    sleep 0.01;
}
sleep 3;
PL
  touch "$tmp/contenders/start" "$tmp/peak.release"
  for pid in "${pids[@]}"; do
    wait "$pid" || rc=$?
  done
  [ "$ready_rc" -eq 0 ] || fail "concurrent runs did not reach $expected held ShellCheck processes"$'\n'"$(cat "$tmp"/run.*.out)"
  [ "$rc" -eq 0 ] || fail "a concurrent fm-lint.sh run failed (rc=$rc)"$'\n'"$(cat "$tmp"/run.*.out)"
  sort -n "$tmp/peak" | tail -1
}

fm_lint_slot_fixture() {  # <name> -> prints the tmp dir
  local tmp root
  tmp=$(fm_test_tmproot "$1")
  mkdir -p "$tmp/bin"
  for root in a b c d; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/$root.sh"
  done
  fm_lint_stub_counting_shellcheck "$tmp/bin" "$tmp/active" "$tmp/peak"
  printf '%s\n' "$tmp"
}

# fm_lint_copy_resolver <bin-directory>: the resolver a copied fm-lint.sh
# sources from its own directory, with the registry it reads.
fm_lint_copy_resolver() {
  cp "$ROOT/bin/fm-tools-lib.sh" "$ROOT/bin/fm-tool.sh" "$ROOT/bin/fm-tools.tsv" "$1/"
}

fm_lint_small_repo() {  # <directory>
  local dir=$1
  mkdir -p "$dir/bin" "$dir/bin/backends" "$dir/tests"
  cp "$LINT" "$ROOT/bin/fm-lint-cache.pl" "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/"
  fm_lint_copy_resolver "$dir/bin"
  cat > "$dir/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$dir/bin/fm-lint-workflows.sh"
  cat > "$dir/bin/library.sh" <<'SH'
#!/usr/bin/env bash
export SHARED_VALUE=ok
case "${1:-}" in ''|.|..|-*|*.git|*[!A-Za-z0-9._-]*) : ;; esac
SH
  cat > "$dir/bin/consumer.sh" <<'SH'
#!/usr/bin/env bash
# shellcheck source=bin/library.sh
. "$(dirname "${BASH_SOURCE[0]}")/library.sh"
printf '%s\n' "$SHARED_VALUE"
SH
  cat > "$dir/bin/caller.sh" <<'SH'
#!/usr/bin/env bash
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/consumer.sh
. "$HERE/consumer.sh"
SH
}

fm_lint_production_repo() {
  local dir=$1 source
  fm_lint_small_repo "$dir"
  for source in "$ROOT"/bin/*.sh; do
    [ "${source##*/}" = fm-lint-workflows.sh ] || cp "$source" "$dir/bin/"
  done
  cp "$ROOT"/bin/backends/*.sh "$dir/bin/backends/"
}


# Run one group's registered selection in registration order; tests/lib.sh's
# fm_test_run_cases owns the selection and refuses an unknown name.
fm_lint_run() {
  # shellcheck disable=SC2154 # Each group assigns fm_lint_test_cases before calling this.
  fm_test_run_cases "${fm_lint_test_cases[@]}" -- "$@"
}
