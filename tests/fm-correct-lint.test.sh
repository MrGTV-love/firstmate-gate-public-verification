#!/usr/bin/env bash
# Behavior tests for bin/fm-correct-lint.py.
#
# Invariant: new/modified lines in bin/*.sh cannot add unguarded "${ARR[@]}" or
# ${#ARR[@]} on empty-initialized arrays under set -u; new/modified lines in
# JSON-parsing bin/*.py or ci/*.py cannot use isinstance(..., int) without
# excluding bool; and bin/fm-pr-auto-review.py CLASSES stays aligned with
# bin/fm-review-runner.py protected-class prompt wording.
# Authority: AGENTS.md Process-correction rules and PRs #606, #628, #659.
# Boundary: bin/fm-correct-lint.py run against disposable git repositories.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-correct-lint)
LINT="$ROOT/bin/fm-correct-lint.py"

make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/bin"
  cat >"$dir/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
set -u
ITEMS=()
SH
  cat >"$dir/bin/parser.py" <<'PY'
#!/usr/bin/env python3
import json
PY
  cat >"$dir/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible", "security-sensitive")
PY
  cat >"$dir/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
OMP_CMD = ["--tools", "read,write,edit,grep,glob"]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$dir" checkout -q -b topic
  printf '%s\n' "$dir"
}

test_bash32_empty_array_ratchet() {
  local repo out rc
  repo=$(make_repo bash32)

  # Red case: unguarded ${#ITEMS[@]} and "${ITEMS[@]}" on new lines must fail.
  cat >>"$repo/bin/sample.sh" <<'SH'
if [ "${#ITEMS[@]}" -gt 0 ]; then
  printf '%s\n' "${ITEMS[@]}"
fi
SH
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unguarded Bash 3.2 empty-array expansion, got $rc: $out"
  # shellcheck disable=SC2016
  case "$out" in
    *'${ITEMS[@]+"${ITEMS[@]}"}'*) ;;
    *) fail "expected error naming Bash 3.2 safe idiom, got: $out" ;;
  esac

  # Green case: Bash 3.2-safe expansion passes.
  cat >"$repo/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
set -u
ITEMS=()
for item in ${ITEMS[@]+"${ITEMS[@]}"}; do
  printf '%s\n' "$item"
done
SH
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 on Bash 3.2-safe empty-array loop"
  pass "bash32 empty-array ratchet rejects unguarded expansions and accepts safe idiom"
}

test_strict_int_json_ratchet() {
  local repo out rc
  repo=$(make_repo strictint)

  # Red case: isinstance(v, int) without bool exclusion in JSON parser fails.
  cat >>"$repo/bin/parser.py" <<'PY'
def parse(raw: str) -> int:
    val = json.loads(raw).get("exit")
    if not isinstance(val, int):
        raise ValueError("bad")
    return val
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on isinstance(..., int) without bool check, got $rc: $out"
  case "$out" in
    *'not isinstance(v, bool)'*) ;;
    *) fail "expected error naming bool exclusion, got: $out" ;;
  esac

  # Green case: excluding bool passes.
  cat >"$repo/bin/parser.py" <<'PY'
#!/usr/bin/env python3
import json

def parse(raw: str) -> int:
    val = json.loads(raw).get("exit")
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValueError("bad")
    return val
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when bool is excluded from int check"
  pass "strict-int JSON ratchet rejects bool-accepting isinstance and accepts bool-excluded check"
}

test_protected_classes_drift() {
  local repo out rc
  repo=$(make_repo drift)

  # Red case: removing security-sensitive from auto-review while runner still prompts it fails.
  cat >"$repo/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible")
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on protected-class drift, got $rc: $out"
  case "$out" in
    *'protected-class drift'*) ;;
    *) fail "expected protected-class drift error, got: $out" ;;
  esac

  # Green case: aligned classes pass.
  cat >"$repo/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible", "security-sensitive")
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when protected classes match"
  pass "protected-class check rejects drift and passes when aligned"
}

test_review_runner_no_shell_tools() {
  local repo out rc
  repo=$(make_repo runner-noshell)

  # Red case (firstmate#720): granting Bash to Claude (tuple or list) or bash to Omp (double or single quotes) must fail.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ["Read", "Write", "Edit", "Glob", "Grep", "Bash", "Skill"]
OMP_CMD = ['--tools', 'read,bash,write,edit,grep,glob']
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when fm-review-runner grants Bash/bash, got $rc: $out"
  case "$out" in
    *'TOOLS grants shell tool(s) (Bash)'*'Omp --tools grants shell tool(s) (bash)'*) ;;
    *) fail "expected errors for both Claude TOOLS and Omp --tools, got: $out" ;;
  esac

  # Red case: augmented TOOLS += ("Bash",) must also fail.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
TOOLS += ("Bash",)
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on TOOLS += (\"Bash\",), got $rc: $out"

  # Red case: non-literal Omp --tools (even named `tools`) must fail closed outside class Claude.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
class Omp:
    def command(self):
        tools = "read,bash"
        return ["omp", "--tools", tools]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on non-literal Omp --tools variable, got $rc: $out"

  # Green case: read-only tools without Bash/bash pass (including Claude's tools variable).
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
OMP_CMD = ["--tools", "read,write,edit,grep,glob"]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when fm-review-runner omits Bash/bash"
  pass "review-runner check rejects Bash/bash tool grants and passes read-only tools"
}

test_heavy_pr_matrix_workflow_guard() {
  local repo out rc
  repo=$(make_repo pr-matrix)
  mkdir -p "$repo/.github/workflows"
  cat >"$repo/.github/workflows/pr-gate.yml" <<'YAML'
name: PR Gate
on:
  pull_request:
    branches: [main]
YAML

  # Red case (firstmate#722): re-enabling pull_request on ci.yml without an exception fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unapproved ci.yml pull_request trigger, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:5: heavy rolling-main workflow defines pull_request'*'pr-gate.yml'*) ;;
    *) fail "expected error naming ci.yml line and pr-gate.yml, got: $out" ;;
  esac

  # Red case: expired inline exception fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=old-rollback expires=2026-12-10 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on expired allow-pr-matrix exception, got $rc: $out"
  case "$out" in
    *'allow-pr-matrix exception expired on 2026-12-10'*) ;;
    *) fail "expected expired exception error, got: $out" ;;
  esac

  # Red case: excepted pull_request followed by unapproved pull_request_target fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  pull_request_target:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unapproved pull_request_target after excepted pull_request, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:8: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 8 for unapproved pull_request_target, got: $out" ;;
  esac

  # Red case: inline exception on pull_request must NOT bleed onto pull_request_target on the next line.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  pull_request: # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request_target:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when pull_request_target follows inline-excepted pull_request, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:6: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 6 for unapproved pull_request_target, got: $out" ;;
  esac

  # Red case: inline on: [push, pull_request] fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on: [push, pull_request]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on inline on: [push, pull_request], got $rc: $out"

  # Red case: multiline flow sequence with unrelated exception on line 1 must still fail on the trigger line.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
# correct-lint: allow-pr-matrix reason=unrelated expires=2026-12-18 approved-by=MrGTV-love
name: CI
on: [push,
  pull_request]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on multiline flow on: [push, pull_request] with unrelated line-1 comment, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:4: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 4 for multiline flow pull_request, got: $out" ;;
  esac

  # Red case: bot-attributed approved-by=github-actions[bot] must fail.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=bot-try expires=2026-12-18 approved-by=github-actions[bot]
  pull_request:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on bot-attributed approved-by=github-actions[bot], got $rc: $out"

  # Green case 1: non-expired dated human-approved exception passes.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  python3 "$LINT" --root "$repo" --base main --today 2026-12-11 >/dev/null \
    || fail "expected exit 0 on non-expired dated allow-pr-matrix exception"

  # Green case 2: ci.yml without pull_request passes.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  workflow_dispatch:
YAML
  python3 "$LINT" --root "$repo" --base main --today 2026-12-11 >/dev/null \
    || fail "expected exit 0 when ci.yml retires pull_request"
  pass "heavy PR matrix workflow check rejects unapproved/expired pull_request triggers and accepts retired or validly excepted ci.yml"
}

fm_test_run_cases \
  test_bash32_empty_array_ratchet \
  test_strict_int_json_ratchet \
  test_protected_classes_drift \
  test_review_runner_no_shell_tools \
  test_heavy_pr_matrix_workflow_guard \
  -- "$@"
