#!/usr/bin/env bash
# bin/fm-test-fixed-waits.py and its bin/fm-lint.sh wiring: a test whose
# positive outcome is decided by a fixed wall-clock bound is refused, while a
# progress-based wait, a loop that does not sleep, a bound annotated as a
# negative assertion, product timeout or pacing, and prose that only names a
# timeout all pass.
#
# Invariant: a fixed wall-clock bound on a positive outcome in a test fails lint
# unless annotated with an allowed class; an fm_test_wait_until wait passes.
# Authority: the repo rule that no test may fail because healthy code was slow,
# with progress-based guards (tests/lib.sh fm_test_wait_until, the --changed
# runner guard) as the only hang bound.
# Boundary: bin/fm-lint.sh, the lint entry point CI and the no-mistakes lint
# step run, and the scanner's own check/report actions.
# The fixture bodies are literal shell, Python and JS text for the scanner, never expanded here.
# shellcheck disable=SC2016
set -u
# shellcheck source=tests/fm-lint-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-lint-helpers.sh"

SCANNER="$ROOT/bin/fm-test-fixed-waits.py"
TMP=$(fm_test_tmproot fm-test-fixed-waits)

scan() {  # <action> <file>; sets out and rc
  rc=0
  out=$(python3 "$SCANNER" "$1" "$2" 2>&1) || rc=$?
}

refused() {  # <name> <suffix> <kind> <body>
  local file="$TMP/refused-$1$2"
  printf '%s\n' "$4" > "$file"
  scan check "$file"
  [ "$rc" -eq 1 ] || fail "$1: a fixed bound was accepted (rc=$rc): $out"
  assert_contains "$out" "fixed wall-clock $3" "$1: the refusal did not name $3"
  assert_contains "$out" "refused-$1$2:" "$1: the refusal did not name the file"
}

accepted() {  # <name> <suffix> <body>
  local file="$TMP/accepted-$1$2"
  printf '%s\n' "$3" > "$file"
  scan check "$file"
  [ "$rc" -eq 0 ] || fail "$1: a legitimate line was refused (rc=$rc): $out"
}

test_refuses_fixed_bounds_on_positive_outcomes() {
  refused seq-poll .sh counted-poll \
    'for _ in $(seq 1 50); do [ -s "$d/pid" ] && break; sleep 0.1; done'
  refused counter-poll .sh counted-poll \
    $'i=0\nwhile [ "$i" -lt 100 ] && [ ! -e "$d/ready" ]; do\n  sleep 0.05\n  i=$((i + 1))\ndone'
  refused brace-poll .sh counted-poll \
    $'for i in {1..40}; do\n  grep -q ok "$log" && break\n  sleep 0.2\ndone'
  refused clock .sh clock-deadline \
    $'deadline=$((SECONDS + 30))\nwhile [ ! -e "$f" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.2; done'
  refused elapsed .sh clock-deadline \
    '[ "$(($(date +%s) - started))" -le 20 ] || fail "the pass stalled"'
  refused timeout .sh timeout-cmd 'out=$(timeout 5 cat "$fifo")'
  refused read-t .sh timeout-cmd 'IFS= read -r -t 10 -u 3 signal || fail "never ready"'
  refused runner .sh script-timeout 'bin/fm-test-run.sh --per-script-timeout-secs 60 tests/x.test.sh'
  refused inactivity .sh inactivity 'fm_test_wait_until --inactivity 5 --while-alive "$pid" -- test -e "$f"'
  refused communicate .py timeout-cmd '    out, err = child.communicate(timeout=15)'
  refused event .py timeout-cmd '    assert entered.wait(10)'
  refused range-poll .py counted-poll $'for _ in range(50):\n    if path.exists():\n        break\n    time.sleep(0.1)'
  refused js-poll .mjs counted-poll 'for (let i = 0; i < 250 && !done(); i += 1) await sleep(20);'
  refused js-race .mjs timeout-cmd 'const timer = setTimeout(() => reject(new Error("late")), 5000);'
  pass "counted polls, clock and elapsed deadlines, timeout commands, read -t, Python and JS timeouts are refused"
}

test_accepts_progress_waits_and_non_waits() {
  accepted wait-until .sh \
    'fm_test_wait_until --while-alive "$pid" --progress-file "$log" -- grep -q ready "$log" || fail "never ready"'
  accepted plain-loop .sh 'until [ -e "$d/ready" ]; do sleep 0.1; done'
  accepted no-sleep .sh 'for i in $(seq 1 100); do printf "%s\n" "$i"; done > "$f"'
  accepted prose .sh 'fail "timeout $timeout never launched: $(cat "$err")"'
  accepted alarm-off .sh 'alarm 0;'
  accepted default-arg .py 'def wait(self, timeout=None):'
  accepted js-sleep .mjs 'await new Promise((resolve) => setTimeout(resolve, 10));'
  accepted option-label .sh '    --inactivity)'
  pass "progress-based waits, unbounded polls, loops without sleep, and prose that names a timeout pass"
}

test_annotations_allow_kept_classes_only() {
  accepted same-line .sh \
    'sleep 2; [ ! -e "$f" ] || fail "woke early"; for _ in $(seq 1 3); do sleep 1; done  # fixed-wait: negative-assertion - no wake within the window'
  accepted block-above .sh \
    $'# The stub must stop itself.\n# fixed-wait: pacing - stub leak cap\nwhile [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done'
  accepted product .py '    result = run(cmd, timeout=1)  # fixed-wait: product-timeout - asserts the expiry path'
  accepted js-annotated .mjs 'setTimeout(() => {}, 30000); // fixed-wait: pacing - keeps the fake peer alive'
  refused detached-comment .sh counted-poll \
    $'# fixed-wait: pacing - this comment is not directly above\n\nfor _ in $(seq 1 5); do sleep 1; done'
  printf '%s\n' 'timeout 5 cat "$f"  # fixed-wait: slow-host - not a class' > "$TMP/bad-class.sh"
  scan check "$TMP/bad-class.sh"
  [ "$rc" -eq 1 ] || fail "an unknown annotation class was accepted: $out"
  assert_contains "$out" "is not one of negative-assertion, product-timeout, pacing" \
    "an unknown annotation class was not named"
  pass "only negative-assertion, product-timeout and pacing annotations on or directly above the site allow a bound"
}

test_report_lists_every_site_with_its_class() {
  printf '%s\n' 'timeout 5 cat "$f"' 'sleep 1; timeout 2 true  # fixed-wait: pacing - paced' > "$TMP/report.sh"
  scan report "$TMP/report.sh"
  [ "$rc" -eq 0 ] || fail "report failed (rc=$rc): $out"
  assert_contains "$out" $'report.sh:1\ttimeout-cmd\tunannotated' "report did not list the unannotated site"
  assert_contains "$out" $'report.sh:2\ttimeout-cmd\tpacing' "report did not list the annotated class"
  assert_contains "$out" 'FIXED_WAITS sites=2 invalid=0' "report did not summarize the sites"
  pass "report lists every site with its class and a summary"
}

test_fm_lint_enforces_the_check() {
  local repo fakebin log rc out
  repo="$TMP/repo"
  mkdir -p "$repo/bin/backends" "$repo/tests"
  cp "$LINT" "$SCANNER" "$ROOT/bin/fm-lint-cache.pl" "$ROOT/bin/fm-tools-lib.sh" "$ROOT/bin/fm-tool.sh" "$ROOT/bin/fm-tools.tsv" "$repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/backends/noop.sh"
  chmod +x "$repo/bin/fm-lint.sh" "$repo/bin/fm-lint-workflows.sh"
  fakebin=$(fm_fakebin "$TMP")
  log="$TMP/shellcheck.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  printf '#!/usr/bin/env bash\nfor _ in $(seq 1 50); do [ -e "$1" ] && break; sleep 0.1; done\n' > "$repo/tests/slow.test.sh"
  rc=0
  out=$(cd "$repo" && CI=true PATH="$fakebin:$PATH" bin/fm-lint.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "full lint accepted a counted poll deadline: $out"
  assert_contains "$out" "tests/slow.test.sh:2: fixed wall-clock counted-poll" "full lint did not name the site"
  rc=0
  out=$(cd "$repo" && PATH="$fakebin:$PATH" bin/fm-lint.sh tests/slow.test.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "explicit-path lint accepted a counted poll deadline: $out"
  printf '#!/usr/bin/env bash\nfm_test_wait_until --progress-file "$1" -- test -e "$1"\n' > "$repo/tests/slow.test.sh"
  rc=0
  out=$(cd "$repo" && CI=true PATH="$fakebin:$PATH" bin/fm-lint.sh 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "full lint refused a progress-based wait (rc=$rc): $out"
  pass "fm-lint.sh refuses a fixed test deadline in full and explicit-path mode and accepts the progress-based wait"
}

test_refuses_fixed_bounds_on_positive_outcomes
test_accepts_progress_waits_and_non_waits
test_annotations_allow_kept_classes_only
test_report_lists_every_site_with_its_class
test_fm_lint_enforces_the_check
