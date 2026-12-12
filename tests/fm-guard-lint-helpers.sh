# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-guard-lint.test.sh.

fixture() {
  local dir="$TMP/$1"
  mkdir -p "$dir/docs/guards" "$dir/bin" "$dir/tests"
  : >"$dir/bin/gguard.sh"
  : >"$dir/tests/gguard.test.sh"
  printf 'fm_guard_event() { :; }\n' >"$dir/bin/gguard-instrumented.sh"
  cat >"$dir/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"system":"firstmate","audited":1,"excluded":[],
 "guards":[{"id":"gguard","owner":"bin/gguard.sh","invariant":"a fixture invariant",
   "layer":"runtime-block","source":"a fixture source","trigger":"a fixture trigger",
   "decision":"deny","fail_direction":"closed","remedy":"bin/gguard.sh --clear <id>",
   "budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gguard.test.sh",
   "tier":"C","harm":"reversible","exemptions":[]}]}
JSON
  printf '{"schema_version":1,"allowed":[]}\n' >"$dir/docs/guards/lint-allowlist.json"
  printf '[]\n' >"$dir/docs/guards/retired.json"
  printf '%s\n' "$dir"
}

# mutate <root> <jq-filter> -> rewrites the registry through the filter.
mutate() {
  local dir=$1 filter=$2 tmp
  tmp="$dir/reg.tmp"
  jq "$filter" "$dir/docs/guards/registry.json" >"$tmp" || fail "jq filter failed: $filter"
  mv "$tmp" "$dir/docs/guards/registry.json"
}

run_lint() {  # <root> [extra args...]
  local dir=$1; shift
  "$LINT" --root "$dir" --mode enforce "$@" 2>&1
}

assert_fails_with() {  # <label> <root> <rule>
  local label=$1 dir=$2 rule=$3 out
  out=$(run_lint "$dir") && fail "$label: expected failure"
  printf '%s\n' "$out" | grep -q "^VIOLATION $rule " \
    || fail "$label: expected VIOLATION $rule, got: $out"
  pass "$label"
}

assert_clean() {  # <label> <root>
  local label=$1 dir=$2 out
  out=$(run_lint "$dir") || fail "$label: expected clean exit, got: $out"
  printf '%s\n' "$out" | grep -q '^VIOLATION ' && fail "$label: unexpected violation: $out"
  pass "$label"
}
