#!/usr/bin/env bash
# fm-dispatch-resolve.sh - resolve one concrete crewmate or scout dispatch
# profile from a task brief with typesafe.ai's System One model (Jev), opt-in.
#
# Usage:
#   fm-dispatch-resolve.sh [--print-request-digest] <brief-file>
#   fm-dispatch-resolve.sh --attempt-journal <new-file> --launch-binding <file> <sha256> [--attempt-closeout <new-file>] <brief-file>
#
#   Attempt journaling is opt-in and uses a new private file in an operator-owned
#   directory. The Level 5 adapter checks the frozen assignment/execution and
#   request digest before any send. The ordinary route and quota policy still
#   apply. Journaling permits the offline registry observer, not the legacy
#   model-using shadow picker. --attempt-closeout records the inner adapter exit and
#   journal digest in a separate private file, before applying routing and quota.
#   An unwritten receipt or incomplete journal does not prove zero usage.
#
#   --print-request-digest prepares the exact adapter input through ordinary
#   rule, brief, and never-send checks, prints only its SHA-256 and exits before
#   transport or quota. It does not read provider credentials. No digest means
#   the request was not prepared or allowed, not a zero-token usage receipt.
#
# Opt-in gate: fm_typesafe_key in bin/fm-typesafe-lib.sh owns credential
#   resolution and precedence.
#   With no key from any source: one "dispatch-resolve: off" line on stderr,
#   nothing on stdout, exit 0, no network call, so firstmate dispatches exactly
#   as today.
#   The key lives in one shell variable and reaches the JevClient helper through
#   file descriptor 3, never on argv or in its environment; nothing logs it.
#   Every HTTP code it receives goes to bin/fm-typesafe-health.sh record, which
#   alerts the captain once on 402, 401, or 403 (docs/configuration.md
#   "TypeSafe account health" owns that contract).
#
# What it does when on with at least one rule: code first filters structured
#   rule project/kind facts, then one JevClient.systemOne call judges referenced
#   semantic Nouls alongside ambiguity, desktop access, model tier and effort.
#   The state is project and the brief's task-specific text; kind stays in code
#   and is never sent. The current
#   ship heading overrides the scout declaration under the brief's # Setup before
#   task extraction. fm-dispatch-project.py derives project from the brief's
#   typed clone path and a frozen data/projects.md registry, never task prose or
#   a caller-typed id. Missing or invalid bindings escalate before anything is
#   sent; rules name positive registered projects, except that a secondmate
#   home's inherited rules may name fleet projects it does not register, which
#   stay inert there. Only an exactly bound local project makes a rule apply.
#   bin/fm-dispatch-level5.ts owns question assembly and effort floors; bun runs
#   it when installed, otherwise node with type stripping.
#   The shared client selects TypeSafe explicitly, retains the raw exchange,
#   validates every answer, and bounds retries within five seconds.
#   After the answer, code combines predicates and applies the support floor
#   (0.6, or min_confidence on that rule), session launch policy, model class,
#   declared approval and quota floors, each
#   profile's declared `provider` and `floor`, and the normalized quota
#   composite over ONE compatible quota-axi --json snapshot and one OMP pool
#   report. Proven exhaustion of every candidate activates the selected rule's
#   declared model-matrix stand-in. The model never sees quota, catalogs, approvals,
#   confidence floors, `why`, or `use`. With no rules, it returns a non-clear
#   result so firstmate keeps using the existing intake.
#   docs/configuration.md "Crew dispatch profiles" owns the declared fields and
#   "Typed dispatch resolution" owns weights, comparisons, gates, and the chosen
#   model-index preflight.
#
# Never-send: docs/configuration.md owns the opt-in list and section markers
#   in $FM_HOME/config/dispatch-never-send. Enabled marked regions are removed
#   from the brief before task extraction; markers without that opt-in stop the
#   whole request. Then every request string is checked for literals.
#   A match, unreadable list, or invalid privacy directive/marker prints one
#   "dispatch-resolve: off (...; nothing sent)" line on stderr without private
#   text, prints nothing on stdout, and exits 0 with no network or quota call.
#
# Output (stdout, TOON-style block):
#   dispatch-resolve:
#     status: clear | ambiguous | escalate | error
#     model/latency_ms/tokens, rule (when excerpt) and confidence (support), support
#     timings: api_ms/quota_ms/local_ms/total_ms
#     usage: input_tokens/output_tokens/jev_cost_usd/jev_input_usd_per_million/returned_model
#   These diagnostics accompany normal resolution and structured errors, but
#   no-rules and missing-project results contain only status/reason; off paths
#   have no stdout.
#   api_ms and its latency_ms alias are JevClient's elapsedMs in whole
#   milliseconds, excluding helper startup but including retries and validation.
#   Unknown api_ms prints null; unknown latency_ms prints -. Unattempted
#   quota_ms prints null.
#   quota_ms and total_ms include helper overhead; total is measured from
#   opted-in setup through rendering, before printing diagnostics.
#   local_ms is the nonnegative residual after subtracting known API and quota
#   durations; unknown stages are not subtracted, so it can include their time.
#   bin/fm-timing-lib.sh owns the epoch-clock implementation used by these stamps.
#   Cost is an estimate at https://docs.typesafe.ai/models (2026-10-01):
#   $0.042 per million input tokens, output free; unavailable usage prints null.
#   model and returned_model accept only numeric Jev version ids, else unknown;
#   returned_model survives quota failures alongside paid-call usage, without
#   echoing arbitrary API text.
#   Only numeric usage and the returned model id are observed, never request text
#   or raw API error bodies, which may echo sensitive input.
#     routing: <ambiguity, desktop capability, model decision, and escalation>
#     fallback: <runner-up rule or declared stand-in taken, and why>
#     reason: <why the status is not clear>
#     candidate: <harness>:<model> provider=.. scope=.. remaining=..% spendPriority=.. runway=.. pool=..
#       quota_score=.. parts=.. weights=.. common=.. bounds=..
#       -> eligible [warning: ..] | eligible, quota-scored; economic rank unknown: <reason>
#          | eligible, unranked: <reason> | not eligible: <reason>
#     profile: --harness <h> [--model <m>] [--effort <e>] [--dispatch-rule <r> --dispatch-route <class:effort>]     (status clear only)
#   clear     -> pass the profile line to fm-spawn.sh unless you state a reason to override
#   ambiguous -> support below the floor or conflicting rule tie; decide as today
#   escalate  -> approval required, unverifiable rule floor, high ambiguity, a
#                desktop capability request, a missing/invalid clone binding,
#                every selected profile
#                filtered out, no candidate rankable, a genuine tie, or a
#                winner whose established runway is shorter than the task horizon
#   error     -> API, network, response, quota-axi, Level 5 adapter runtime, or
#                chosen-profile model-index preflight failure; decide as today
#   Every outcome exits 0 so an intake is never blocked by this tool.
#   Exit 2 only for a usage or configuration error (unreadable brief, an
#   existing unreadable rules file, malformed rules, model-index/profile
#   resolution failure, or missing jq), which is actionable, never selected around.
#   A malformed or unresolvable rules error names the offending field, the rules
#   file, the model index it resolves against, and the rerun command, so the
#   intake can repair the file without guessing.
#
# Task record: for <data>/<id>/brief.md, where <data> is FM_DATA_OVERRIDE,
#   else $FM_HOME/data, every run except --print-request-digest first removes
#   <data>/<id>/dispatch-resolution.json, then every outcome except exit 2 writes
#   {"task", "status" (clear, ambiguous, escalate, error, or off), "profile"}
#   there; profile holds harness, model, and effort on clear and is null
#   otherwise. fm-spawn.sh reads it as the task's dispatch decision.
#
# Result log: every resolve that reaches a status appends one JSON line to
#   data/dispatch-resolve.jsonl (FM_DATA_OVERRIDE moves its directory). Off paths
#   and exit-2 usage or configuration errors have no status and write nothing.
#   No brief text, request, API body, or credential is ever written; a failed
#   write is silent. docs/configuration.md "Typed dispatch resolution" ("Result
#   log") owns the fields and the block-rate measurement.
#
# Environment:
#   TYPESAFE_API_KEY is the only setting that changes resolution.
#   FM_MODEL_PICKER_SHADOW, when on, runs the observe-only shadow picker after
#   the result is printed; it never changes the status, output or exit code
#   (docs/configuration.md "Shadow model picker (FM_MODEL_PICKER_SHADOW)").
#
# Authority: this tool never replaces firstmate's judgment, quota-array-dispatch,
#   the captain-approval gate, or fm-spawn.sh validation; it publishes one
#   inspectable answer plus every candidate's evidence, in code.
set -u

SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ] || SCRIPT_DIR=.
# shellcheck source=bin/fm-typesafe-lib.sh
. "$SCRIPT_DIR/fm-typesafe-lib.sh"

SCRIPT_DIR="$(cd "$SCRIPT_DIR" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-dispatch-capacity-lib.sh
. "$SCRIPT_DIR/fm-dispatch-capacity-lib.sh"
# shellcheck source=bin/fm-env-lib.sh
. "$SCRIPT_DIR/fm-env-lib.sh"
# shellcheck source=bin/fm-timing-lib.sh
. "$SCRIPT_DIR/fm-timing-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-model-picker-shadow-lib.sh
. "$SCRIPT_DIR/fm-model-picker-shadow-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"

CONFIDENCE_FLOOR=0.6
TS_INPUT_USD_PER_MILLION=0.042
RESOLVE_LOG="${FM_DATA_OVERRIDE:-$FM_HOME/data}/dispatch-resolve.jsonl"

# Append one record per finished resolve to the private result log, so the
# block rate (every status other than clear) can be measured. Arguments: status,
# reason, and the resolution result JSON when there is one. A record holds only
# the status, the matched option names, the chosen profile, the numeric
# confidence and floor, a coarse reason, and a UTC timestamp; every value comes
# from validated answer fields or local configuration, never from the brief,
# the request, an API body, or a credential. A failed write is silent and never
# changes the result.
log_result() {
  local line
  command -v jq >/dev/null 2>&1 || return 0
  [ ! -L "$RESOLVE_LOG" ] || return 0
  line=$(jq -cn --arg status "$1" --arg reason "$2" --argjson r "${3:-null}" '
    def option: if type == "string" and test("\\A(rule_[0-9]+|default)\\z") then . else null end;
    def num: if type == "number" then . else null end;
    def text: if type == "string" and length > 0 then .[0:240] else null end;
    def profile: if type == "object" then {harness: (.harness | text), model: (.model | text), effort: (.effort | text)} else null end;
    {ts: (now | floor | todate), status: $status,
     choice: ($r.choice | option), rule: ($r.rule | option), selected: ($r.selected | option),
     profile: ($r.chosen.profile | profile),
     confidence: ($r.confidence | num), floor: ($r.floor | num),
     reason: ($reason | text)}' 2>/dev/null) || return 0
  mkdir -p "${RESOLVE_LOG%/*}" 2>/dev/null || return 0
  printf '%s\n' "$line" >> "$RESOLVE_LOG" 2>/dev/null || true
}

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
TASK_ID='' TASK_RECORD=''
record_task() {  # <status> [profile-json]
  [ -n "$TASK_RECORD" ] || return 0
  if ! { jq -cn --arg task "$TASK_ID" --arg status "$1" --argjson profile "${2:-null}" \
      '{task: $task, status: $status, profile: $profile}' > "$TASK_RECORD.tmp.$$" \
      && mv -f -- "$TASK_RECORD.tmp.$$" "$TASK_RECORD"; } 2>/dev/null; then
    rm -f -- "$TASK_RECORD.tmp.$$"
    echo "dispatch-resolve: could not write $TASK_RECORD" >&2
    return 1
  fi
}
# A malformed rules file is only actionable when the reader knows which field,
# which files produce the answer, and how to ask again. The detail comes from the
# validator's one-line field diagnostic, so the fix stays on one stderr line.
die_rules() {
  die "malformed rules file: $RULES_PATH - $1; fix that field in $RULES_PATH resolved against $CONFIG/model-index.json, then rerun bin/fm-dispatch-resolve.sh <brief>"
}
escalate_unsent() {
  if [ "$PRINT_REQUEST_DIGEST" = 1 ]; then
    echo "dispatch-resolve: request digest unavailable ($1)" >&2
    exit 0
  fi
  log_result escalate "$1"
  record_task escalate || true
  printf 'dispatch-resolve:\n  status: escalate\n  reason: %s\n' "$1"
  exit 0
}
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

BRIEF='' PROJECT='' RULES_PATH="$CONFIG/crew-dispatch.json" RULES=''
NEVER_SEND_PATH="$CONFIG/dispatch-never-send"
PRINT_REQUEST_DIGEST=0
ATTEMPT_JOURNAL='' LAUNCH_BINDING='' LAUNCH_BINDING_SHA256='' ATTEMPT_REGISTRY='' ATTEMPT_CLOSEOUT=''
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --print-request-digest) PRINT_REQUEST_DIGEST=1; shift ;;
    --attempt-journal)
      [ $# -ge 2 ] && [ -n "$2" ] && [ -z "$ATTEMPT_JOURNAL" ] || die 'expected one --attempt-journal path'
      ATTEMPT_JOURNAL=$2; shift 2 ;;
    --attempt-closeout)
      [ $# -ge 2 ] && [ -n "$2" ] && [ -z "$ATTEMPT_CLOSEOUT" ] || die 'expected one --attempt-closeout path'
      ATTEMPT_CLOSEOUT=$2; shift 2 ;;
    --launch-binding)
      [ $# -ge 3 ] && [ -n "$2" ] && [[ "$3" =~ ^[a-f0-9]{64}$ ]] && [ -z "$LAUNCH_BINDING" ] \
        || die 'expected one --launch-binding path and SHA-256'
      LAUNCH_BINDING=$2; LAUNCH_BINDING_SHA256=$3; shift 3 ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$BRIEF" ] || die "one brief file only"; BRIEF=$1; shift ;;
  esac
done
ATTEMPT_ARGS=()
if [ -n "$ATTEMPT_JOURNAL$LAUNCH_BINDING" ]; then
  [ "$PRINT_REQUEST_DIGEST" = 0 ] && [ -n "$ATTEMPT_JOURNAL" ] && [ -n "$LAUNCH_BINDING" ] \
    || die 'attempt journaling needs both options and cannot run in digest-only mode'
  if fm_model_picker_shadow_enabled; then
    [ -n "${FM_MODEL_PICKER_REGISTRY:-}" ] \
      || die 'attempt journaling does not cover the model-using shadow picker'
    ATTEMPT_REGISTRY=$FM_MODEL_PICKER_REGISTRY
  fi
  ATTEMPT_ARGS=(--attempt-journal "$ATTEMPT_JOURNAL" --launch-binding "$LAUNCH_BINDING" "$LAUNCH_BINDING_SHA256")
fi
if [ -n "$ATTEMPT_CLOSEOUT" ]; then
  [ -n "$ATTEMPT_JOURNAL" ] || die 'attempt closeout requires attempt journaling'
  python3 - "$ATTEMPT_CLOSEOUT" "$ATTEMPT_JOURNAL" <<'PY' || die 'attempt closeout must name a new file distinct from the journal'
import os, sys
output, journal = sys.argv[1:]
valid = not os.path.lexists(output) and os.path.realpath(output) != os.path.realpath(journal)
raise SystemExit(0 if valid else 1)
PY
fi
# Matched against the same data directory fm-brief.sh and fm-spawn.sh use, so a
# FM_DATA_OVERRIDE home records where fm-spawn.sh reads. Digest-only mode is not
# a resolution and leaves any record alone.
if [ "$PRINT_REQUEST_DIGEST" = 0 ] && [ -n "$BRIEF" ]; then
  task_dir=$(CDPATH='' cd -- "$(dirname -- "$BRIEF")" 2>/dev/null && pwd -P) || task_dir=''
  data_dir=$(CDPATH='' cd -- "${FM_DATA_OVERRIDE:-$FM_HOME/data}" 2>/dev/null && pwd -P) || data_dir=''
  if [ "$(basename -- "$BRIEF")" = brief.md ] && [ -n "$task_dir" ] && [ -n "$data_dir" ] \
    && [ "$(dirname -- "$task_dir")" = "$data_dir" ]; then
    TASK_ID=$(basename -- "$task_dir")
    TASK_RECORD="$task_dir/dispatch-resolution.json"
    if [ -e "$TASK_RECORD" ] || [ -L "$TASK_RECORD" ]; then
      rm -f -- "$TASK_RECORD" || die "could not clear the previous dispatch resolution: $TASK_RECORD"
    fi
  fi
fi

# ---- opt-in gate ---------------------------------------------------------------
if [ "$PRINT_REQUEST_DIGEST" = 0 ] && ! fm_typesafe_key "$FM_HOME"; then
  echo "dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and $FM_HOME/.env or the primary home .env)" >&2
  record_task off || true
  exit 0
fi

RUN_T0=$(fm_timing_now_ms)
LAT_MS=null QUOTA_MS=null RESPONSE_VALID=0

# ---- inputs --------------------------------------------------------------------
[ -n "$BRIEF" ] || die "brief file required (see --help)"
[ -r "$BRIEF" ] || die "brief file not readable: $BRIEF"
[ -e "$RULES_PATH" ] || [ -L "$RULES_PATH" ] || escalate_unsent 'no rules to match'
[ -r "$RULES_PATH" ] || die "rules file not readable: $RULES_PATH; fix that path or its permissions, then rerun bin/fm-dispatch-resolve.sh <brief>"
command -v jq >/dev/null 2>&1 || die "jq required"
MODEL_CONFIG=$(mktemp -d "${TMPDIR:-/tmp}/fm-dispatch-resolve.XXXXXX") || die "mktemp failed"
trap 'rm -rf "$MODEL_CONFIG"' EXIT
RULES="$MODEL_CONFIG/rules.json"
if [ -e "$CONFIG/model-index.json" ] || [ -L "$CONFIG/model-index.json" ]; then
  cp "$CONFIG/model-index.json" "$MODEL_CONFIG/model-index.json" || die "could not snapshot model index"
fi
# This private working copy is rewritten below even when the source is read-only.
cat "$RULES_PATH" > "$RULES" || die "could not snapshot rules file: $RULES_PATH"
jq -e . "$RULES" >/dev/null 2>&1 || die "malformed rules file: $RULES_PATH (not JSON); fix the JSON syntax in $RULES_PATH resolved against $CONFIG/model-index.json, then rerun bin/fm-dispatch-resolve.sh <brief>"
# Resolve roles against the frozen index offline; only the chosen profile's
# catalog is checked, after the never-send filter permits this intake to reach
# the network.
RESOLVED_RULES=$(FM_CONFIG_OVERRIDE="$MODEL_CONFIG" "$SCRIPT_DIR/fm-model-index.sh" profiles "$RULES") \
  || die "profiles in $RULES_PATH do not resolve against $CONFIG/model-index.json; fix the harness, model, role, or effort field named above, then rerun bin/fm-dispatch-resolve.sh <brief>"
printf '%s\n' "$RESOLVED_RULES" > "$RULES" || die "could not write resolved rules snapshot"
python3 "$SCRIPT_DIR/fm-dsh.py" normalize "$RULES" "$RULES" || die "a profile's harness contradicts its DeepSeek model, or a dsh profile lacks a concrete DeepSeek model"
chmod 400 "$RULES" || die "could not protect rules snapshot"
VERIFIED_HARNESSES=$(fm_control_harnesses | jq -Rsc 'split("\n") | map(select(length > 0))')

# The fields this tool consumes must be well formed; bootstrap owns the wider
# schema diagnostic, but an intake never selects around a malformed file.
rules_err=$(jq -r --argjson verified_harnesses "$VERIFIED_HARNESSES" --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
  def verified($h): $verified_harnesses | index($h);
  def provider_id($p): ($p | type) == "string" and ($p | test($provider_re));
  def effort_ok($h; $m; $e):
    if $e == null then true
    elif ($e | type) != "string" then false
    elif $e == "ultra" then (($h == "pi" or $h == "pi-signed") and (($m | type) == "string") and ($m | startswith("codex-native/")) and ($m | length) > 13)
    elif $h == "claude" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "codex" then ((["low","medium","high","xhigh"] | index($e)) != null or ($e == "max" and $m == "gpt-5.6-luna"))
    elif $h == "grok" or $h == "agy" then (["low","medium","high"] | index($e)) != null
    elif $h == "pi" or $h == "pi-signed" or $h == "omp" or $h == "muse" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "dsh" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "rovo" then (["low","medium","high","max"] | index($e)) != null
    elif $h == "opencode" or $h == "kimi" or $h == "cursor" then false
    else (["low","medium","high","xhigh","max"] | index($e)) != null end;
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def floor_bad($f; $need_provider):
    ($f | type) != "object"
    or (($f.scope | type) != "string") or (($f.scope | length) == 0)
    or (($f.min_percent | type) != "number") or ($f.min_percent < 0) or ($f.min_percent > 100)
    or (if $need_provider
        then (provider_id($f.provider) | not)
        else ($f | has("provider"))
        end);
  def profile_bad($p):
    ($p | type) != "object"
    or (($p.harness | type) != "string") or (($p.harness | length) == 0)
    or ($p | has("model") and ((.model | type) != "string" or (.model | length) == 0))
    or ($p | has("effort") and ((.effort | type) != "string" or (.effort | length) == 0))
    or ($p | has("provider") and (provider_id(.provider) | not))
    or ($p | has("floor") and floor_bad(.floor; false));
  def duplicate_profiles($items):
    ($items | map([.harness, (.model // null), (.effort // null)] | @json)) as $keys
    | ($keys | length) != ($keys | unique | length);
  if type != "object" then "top-level value must be an object"
  elif has("rules") and (.rules | type) != "array" then "rules must be an array"
  elif any((.rules // [])[]; type != "object") then "each rule must be an object"
  elif any((.rules // [])[]; (.when | type) != "string" or (.when | length) == 0) then "each rule needs non-empty when"
  elif any((.rules // [])[]; (profiles(.use) | length) == 0) then "each rule needs at least one use profile"
  elif any((.rules // [])[]; has("approval") and .approval != "captain") then "approval must be \"captain\" when present"
  elif any((.rules // [])[]; has("min_confidence") and ((.min_confidence | type) != "number" or .min_confidence < 0 or .min_confidence > 1)) then "min_confidence must be a number from 0 through 1 when present"
  elif has("task_horizon_minutes") and ((.task_horizon_minutes | type) != "number" or .task_horizon_minutes <= 0) then "task_horizon_minutes must be a positive number when present"
  elif any((.rules // [])[]; has("select") and ((.select | type) != "string" or (.select | length) == 0)) then "select must be a non-empty string"
  elif any((.rules // [])[]; has("select") and .select != "quota-balanced") then
    "unknown select: " + ([.rules[] | select(has("select") and .select != "quota-balanced") | .select] | unique | join(", "))
  elif any((.rules // [])[]; has("floor") and floor_bad(.floor; true)) then "rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\\z"
  elif any((.rules // [])[] | profiles(.use)[]; profile_bad(.)) then "each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif any((.rules // [])[]; duplicate_profiles(profiles(.use))) then "each rule use must not contain duplicate harness, model, and effort profiles"
  elif any((.rules // [])[] | profiles(.use)[]; (verified(.harness) | not)) then "each use profile must name a verified harness"
  elif any((.rules // [])[] | profiles(.use)[]; (effort_ok(.harness; .model; .effort) | not)) then "each use profile effort must be supported by its harness and model"
  elif has("default") and (profiles(.default) | length) == 0 then "default must be a profile object or non-empty profile array"
  elif has("default") and any(profiles(.default)[]; profile_bad(.)) then "each default profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif has("default") and duplicate_profiles(profiles(.default)) then "default must not contain duplicate harness, model, and effort profiles"
  elif has("default") and any(profiles(.default)[]; (verified(.harness) | not)) then "each default profile must name a verified harness"
  elif has("default") and any(profiles(.default)[]; (effort_ok(.harness; .model; .effort) | not)) then "each default profile effort must be supported by its harness and model"
  else empty end
' "$RULES" 2>/dev/null) || die "malformed rules file: $RULES_PATH (not JSON); fix the JSON syntax in $RULES_PATH resolved against $CONFIG/model-index.json, then rerun bin/fm-dispatch-resolve.sh <brief>"
[ -z "$rules_err" ] || die_rules "$rules_err"
jq -e "$FM_DISPATCH_VALID_FALLBACK_JQ"'all((.rules // [])[]; (has("fallback") | not) or (.fallback | valid_fallback)) and
  ((has("default_fallback") | not) or (.default_fallback | valid_fallback))' "$RULES" >/dev/null 2>&1 \
  || die_rules "invalid fallback configuration"

missing_provider=$(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ((.rules // [])[] | profiles(.use)[] | select(has("provider") | not) | "use\t\(.harness)"),
  (profiles(.default // null)[] | select(has("provider") | not) | "default\t\(.harness)")
' "$RULES" | while IFS=$'\t' read -r location harness; do
  if ! fm_quota_single_provider_for_harness "$harness" >/dev/null; then
    printf '%s\t%s\n' "$location" "$harness"
  fi
done)
if [ -n "$missing_provider" ]; then
  missing_provider_detail=''
  while IFS=$'\t' read -r location harness; do
    missing_provider_detail="${missing_provider_detail:+$missing_provider_detail; }$location profiles whose harness lacks one authoritative provider family require provider: $harness"
  done <<< "$missing_provider"
  die_rules "$missing_provider_detail"
fi

# ---- harness -> provider map, from the single owner in fm-quota-axi-lib.sh -----
PMAP='{}'
while IFS= read -r h; do
  [ -n "$h" ] || continue
  p=$(fm_quota_single_provider_for_harness "$h" 2>/dev/null) || p=''
  PMAP=$(jq -c --arg h "$h" --arg p "$p" '. + {($h): (if $p == "" then null else $p end)}' <<<"$PMAP")
done < <(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ([((.rules // [])[]) | profiles(.use)[]] + profiles(.default // null))
  | map(.harness) | unique | .[]' "$RULES")

RULE_COUNT=$(jq -r '(.rules // []) | length' "$RULES")

# Response model text is untrusted: only numeric Jev version ids are reported.
JEV_MODEL_ID_JQ='
  def jev_model_id:
    if type == "string" and length <= 80 and test("\\Ajev-[0-9]+(\\.[0-9]+)*\\z")
    then . else null end;'

# Append diagnostics to both success and error results without changing routing.
# Read only validated metadata; API errors can echo the key or private brief.
emit_telemetry() {
  local end total local_ms
  end=$(fm_timing_now_ms)
  total=$(( end - RUN_T0 ))
  [ "$total" -ge 0 ] || total=0
  local_ms=$(( total - ${LAT_MS/null/0} - ${QUOTA_MS/null/0} ))
  [ "$local_ms" -ge 0 ] || local_ms=0
  printf '  timings: api_ms=%s quota_ms=%s local_ms=%s total_ms=%s\n' \
    "$LAT_MS" "$QUOTA_MS" "$local_ms" "$total"
  if [ "$RESPONSE_VALID" -eq 1 ]; then
    jq -r --argjson price "$TS_INPUT_USD_PER_MILLION" "$JEV_MODEL_ID_JQ"'
      def count: if type == "number" and . >= 0 and . == floor then . else null end;
      (.usage.input_tokens | count) as $input |
      (.usage.output_tokens | count) as $output |
      "  usage: input_tokens=\($input) output_tokens=\($output) jev_cost_usd=\(if $input == null then null else $input * $price / 1000000 end) jev_input_usd_per_million=\($price) returned_model=\(.model | jev_model_id)"
    ' "$RESP_FILE" 2>/dev/null || true
  else
    printf '  usage: input_tokens=null output_tokens=null jev_cost_usd=null jev_input_usd_per_million=%s returned_model=null\n' "$TS_INPUT_USD_PER_MILLION"
  fi
}

emit_error() {
  local reason=$1
  echo "dispatch-resolve: error ($reason)" >&2
  [ "$PRINT_REQUEST_DIGEST" = 0 ] || exit 0
  log_result error "$reason"
  record_task error || true
  printf 'dispatch-resolve:\n  status: error\n  reason: %s\n' "$reason"
  emit_telemetry
  run_shadow error "$reason"
  exit 0
}

if [ "$RULE_COUNT" -eq 0 ]; then
  escalate_unsent 'no rules to match'
fi

RESP_FILE="$MODEL_CONFIG/response.json"
QUOTA="$MODEL_CONFIG/quota.json"
TASK_TEXT="$MODEL_CONFIG/task.txt"
SEND_TEXT="$MODEL_CONFIG/privacy-scan.txt"

# ---- shadow model picker (observe only) ---------------------------------------
# Off unless FM_MODEL_PICKER_SHADOW is an explicit on value; every other value leaves
# dispatch untouched and reads no model-picker data. On, the picker runs AFTER this
# resolver's own result is printed, behind a hard time bound, with all output discarded:
# it can never change the status, the profile line, or the exit code. Its evidence goes
# only to the calibration store in the picker's private data root.
# measured: value=20 date=2026-10-23 host=Mac-Studio margin=1.3 (the shadow stage makes at most three bounded provider calls, each with a five-second deadline; one stalled-call run measured 5.2 s, so three fit inside this bound)
SHADOW_TIMEOUT_SECONDS=20
run_shadow() {  # <status> [reason]
  local status=$1 reason=${2:-} result_file shadow_key=${TYPESAFE_API_KEY_PRIVATE:-}
  local observer=("$SCRIPT_DIR/fm-model-picker-shadow.sh")
  [ "$PRINT_REQUEST_DIGEST" = 0 ] || return 0
  fm_model_picker_shadow_enabled || return 0
  if [ -n "$ATTEMPT_JOURNAL" ]; then
    [ -n "$ATTEMPT_REGISTRY" ] || return 0
    # Pin the offline mode in the observer's environment and withhold the key.
    observer=(env "FM_MODEL_PICKER_REGISTRY=$ATTEMPT_REGISTRY" "${observer[@]}")
    shadow_key=''
  fi
  result_file="$MODEL_CONFIG/shadow-result.json"
  if [ -z "${RESULT:-}" ]; then
    printf '{}'
  elif [ "$status" = clear ] && [ -n "$ATTEMPT_REGISTRY" ]; then
    # The ordinary adapter already checked this launch binding before transport.
    jq -c --arg binding "$LAUNCH_BINDING_SHA256" '. + {route_launch_binding_sha256:$binding}' <<< "$RESULT"
  else
    printf '%s' "$RESULT"
  fi > "$result_file" || { rm -f "$result_file"; return 0; }
  fm_run_timed "$SHADOW_TIMEOUT_SECONDS" "${observer[@]}" --observe \
    --brief "${BRIEF:-/dev/null}" --task-text "${TASK_TEXT:-/dev/null}" \
    --rules "${RULES:-/dev/null}" --result "$result_file" --quota "${QUOTA:-/dev/null}" \
    --status "$status" --reason "$reason" --never-send "$NEVER_SEND_PATH" \
    --project "${PROJECT:-}" \
    3< <(printf '%s' "$shadow_key") >/dev/null 2>/dev/null || true
  rm -f "$result_file"
  return 0
}

never_send_off() {
  echo "dispatch-resolve: off ($1; nothing sent)" >&2
  record_task off || true
  run_shadow withheld "$1"
  exit 0
}

# Snapshot and validate privacy policy before reading any outgoing brief text.
NEVER_SEND_LIST=''
never_send_load() {
  fm_typesafe_policy_marked_sections "$NEVER_SEND_PATH" \
    || never_send_off "$FM_TYPESAFE_WITHHELD_REASON"
  [ -e "$NEVER_SEND_PATH" ] || [ -L "$NEVER_SEND_PATH" ] || return 0
  NEVER_SEND_LIST=$(jq -Rr 'gsub("\\s+"; " ")' "$NEVER_SEND_PATH" 2>/dev/null) \
    || never_send_off "could not read $NEVER_SEND_PATH"
}

# Checks every string value and object key the request carries. grep stderr can echo the pattern.
never_send_check() {
  local value n=0 rc
  [ -n "$NEVER_SEND_LIST" ] || return 0
  jq -r '.. | (strings, (objects | keys_unsorted[])) | gsub("\\s+"; " ")' <<<"$REQUEST" > "$SEND_TEXT" 2>/dev/null \
    || never_send_off "could not extract the request text to check"
  while IFS= read -r value; do
    n=$((n + 1))
    value=${value# }
    value=${value% }
    case "$value" in
      ''|'#'*) continue ;;
    esac
    grep -qiF -e "$value" "$SEND_TEXT" 2>/dev/null; rc=$?
    case "$rc" in
      0) never_send_off "brief text matches $NEVER_SEND_PATH line $n" ;;
      1) ;;
      *) never_send_off "could not check the request text against $NEVER_SEND_PATH line $n" ;;
    esac
  done <<<"$NEVER_SEND_LIST"
}

# fm_typesafe_brief_task owns marker removal and the task-section extraction
# shared with worker skill selection.
never_send_load
KIND=ship
if ! fm_brief_heading_present "$BRIEF" '# Current ship Firstmate spec' &&
  grep -qxF 'This is a SCOUT task: the deliverable is a written report, not a PR.' \
    < <(fm_brief_heading_parse "$BRIEF" '# Setup' unfenced-body); then KIND=scout; fi
fm_typesafe_brief_task "$BRIEF" "$NEVER_SEND_PATH" "$TASK_TEXT" "$KIND" \
  || never_send_off "$FM_TYPESAFE_WITHHELD_REASON"
# The TypeScript adapter runs under bun when installed, else node with type
# stripping, exactly as bin/fm-jev-guard-hook.sh runs the vendored guard.
INHERITED_POLICY=0
! fm_root_is_secondmate_home "$FM_HOME" || INHERITED_POLICY=1
if command -v bun >/dev/null 2>&1; then
  LEVEL5=(env "FM_DISPATCH_INHERITED_POLICY=$INHERITED_POLICY" bun "$SCRIPT_DIR/fm-dispatch-level5.ts")
elif command -v node >/dev/null 2>&1; then
  LEVEL5=(env "FM_DISPATCH_INHERITED_POLICY=$INHERITED_POLICY" node --experimental-strip-types --no-warnings "$SCRIPT_DIR/fm-dispatch-level5.ts")
else
  emit_error "neither bun nor node installed"
fi
python3 "$SCRIPT_DIR/fm-dispatch-project.py" snapshot "$FM_HOME" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "${FM_DATA_OVERRIDE:-$FM_HOME/data}/projects.md" \
  >"$MODEL_CONFIG/projects.json" 2>"$MODEL_CONFIG/project.err" || escalate_unsent "$(cat "$MODEL_CONFIG/project.err")"
validate_rc=0
validate_err=$("${LEVEL5[@]}" validate "$RULES" "$MODEL_CONFIG/projects.json" 2>&1 >/dev/null) || validate_rc=$?
case "$validate_rc" in
  0) ;;
  65) die_rules "$validate_err" ;;
  *) [ -z "$validate_err" ] || printf '%s\n' "$validate_err" >&2; emit_error "Level 5 rules validation could not run" ;;
esac
PROJECT=$(python3 "$SCRIPT_DIR/fm-dispatch-project.py" resolve "$BRIEF" "$MODEL_CONFIG/projects.json" "$TASK_TEXT" \
  2>"$MODEL_CONFIG/project.err") || escalate_unsent "$(cat "$MODEL_CONFIG/project.err")"
"${LEVEL5[@]}" prepare "$RULES" "$TASK_TEXT" "$PROJECT" "$KIND" "$MODEL_CONFIG/projects.json" > "$MODEL_CONFIG/level5-request.json" \
  || emit_error "Level 5 request preparation failed"
REQUEST=$(cat "$MODEL_CONFIG/level5-request.json")
never_send_check
if [ "$PRINT_REQUEST_DIGEST" = 1 ]; then
  # Hash the exact stdin bytes below, including command substitution's removal
  # of the preparer's final newline. Do not emit or persist the request here.
  printf '%s' "$REQUEST" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' \
    || die 'could not fingerprint dispatch request'
  exit 0
fi
# The complete upstream exchange is preserved until policy derives its view.
api_rc=0
API_RESPONSE=$(printf '%s' "$REQUEST" | "${LEVEL5[@]}" call "${ATTEMPT_ARGS[@]+"${ATTEMPT_ARGS[@]}"}" \
  3< <(printf '%s' "$TYPESAFE_API_KEY_PRIVATE") 2>"$MODEL_CONFIG/call.err") || api_rc=$?
cat "$MODEL_CONFIG/call.err" >&2
# Report the code at once so a credit or key failure does not wait for the next
# watcher probe; the health tool ignores every other code and never blocks this.
if [ "$api_rc" -eq 0 ]; then HTTP=200
else HTTP=$(sed -n 's/^dispatch-level5: TypeSafe HTTP \([0-9][0-9][0-9]\)$/\1/p' "$MODEL_CONFIG/call.err" | head -n 1); fi
[ -z "${HTTP:-}" ] || FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-typesafe-health.sh" record "$HTTP" dispatch-resolve </dev/null >/dev/null 2>&1 || true
if [ -n "$ATTEMPT_CLOSEOUT" ]; then
  # Observe the inner adapter, not the resolver's later structured exit code.
  # Never change a route result because the measurement write failed after send.
  if ! python3 - "$ATTEMPT_JOURNAL" "$ATTEMPT_CLOSEOUT" "$LAUNCH_BINDING_SHA256" "$api_rc" "$MODEL_CONFIG/call.err" 2>/dev/null <<'PY'; then
import hashlib, json, os, stat, sys
from pathlib import Path
journal, output, plan, status, diagnostic = sys.argv[1:]
code = int(status)
digest, verified = None, False
try:
    with os.fdopen(os.open(journal, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError('not a journal file')
        raw = handle.read(65537)
    if len(raw) <= 65536 and raw.endswith(b'\n'):
        digest = hashlib.sha256(raw).hexdigest()
        records = raw.splitlines()
        verified = (len(records) >= 2 and
                    json.loads(records[0]) == dict(kind='opened', version=4, launch_binding_sha256=plan) and
                    json.loads(records[-1]) == dict(kind='closed', valid_response=(code == 0)) and
                    b'dispatch-level5: attempt journal closeout unverified' not in Path(diagnostic).read_bytes())
except (OSError, ValueError, RecursionError):
    pass
receipt = dict(launch_binding_sha256=plan, exit_code=code, timed_out=False,
               journal_unverified=not verified, journal_sha256=digest)
with os.fdopen(os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as handle:
    handle.write(json.dumps(receipt, separators=(',', ':')) + '\n')
    handle.flush()
    os.fsync(handle.fileno())
PY
    echo 'dispatch-resolve: attempt closeout not retained' >&2
  fi
fi
[ "$api_rc" -eq 0 ] || emit_error "Level 5 API request failed"
printf '%s' "$API_RESPONSE" > "$RESP_FILE"
LAT_MS=$(jq -r '.meta.elapsedMs | floor' "$RESP_FILE")
RESPONSE_VALID=1
allowed_harnesses='[]'
while IFS= read -r harness; do
  if fm_session_launch_policy_check "$CONFIG" "$harness" 2>/dev/null; then
    allowed_harnesses=$(jq -cn --argjson a "$allowed_harnesses" --arg h "$harness" '$a + [$h]')
  fi
done < <(jq -r '[(.rules[].use | if type == "array" then .[] else . end),
  (.default // [] | if type == "array" then .[] else . end)] | map(.harness) | unique[]' "$RULES")
# apply consumes the same frozen rule set and validated questions as prepare.
# This is a private derived snapshot, not a rewrite of the captain's policy.
chmod 600 "$RULES"
NORMALIZED=$("${LEVEL5[@]}" apply "$RULES" "$RESP_FILE" "$MODEL_CONFIG/level5-request.json" "$KIND" "$allowed_harnesses" \
  "$FM_DISPATCH_CHEAP_CLASS_RE" "$FM_DISPATCH_MAX_EFFORT_RE" "$MODEL_CONFIG/projects.json") \
  || emit_error "Level 5 response or mapping failed"
DISPATCH_ROUTE=$(jq -r '.route.model | "\(.model):\(.effort)"' <<<"$NORMALIZED")
[[ "$DISPATCH_ROUTE" =~ $FM_DISPATCH_ROUTE_RE ]] || emit_error "Level 5 route is not a typed class and effort"
printf '%s' "$NORMALIZED" > "$RESP_FILE"

# ---- quota evidence: one quota-axi --json snapshot -----------------------------
command -v quota-axi >/dev/null 2>&1 || emit_error "quota-axi not installed"
fm_quota_axi_compatible || emit_error "quota-axi requires >= $FM_QUOTA_AXI_MIN; installed version is older, unreadable, or unparseable"
Q0=$(fm_timing_now_ms)
quota_rc=0
quota-axi --json > "$QUOTA" 2>/dev/null || quota_rc=$?
Q1=$(fm_timing_now_ms)
QUOTA_MS=$(( Q1 - Q0 ))
[ "$QUOTA_MS" -ge 0 ] || QUOTA_MS=0
[ "$quota_rc" -eq 0 ] || emit_error "quota-axi --json failed"
fm_quota_json_valid < "$QUOTA" || emit_error "quota-axi --json returned an invalid snapshot"
OMP_POOLS='{}'
omp_models=$(jq -r '[(.rules[]?.use // []), (.default // [])] | .[] |
  (if type == "array" then .[] else . end) |
  select(.harness == "omp" and (.model // "" | startswith("openai-codex/"))) | .model' "$RULES" | sort -u)
if [ -n "$omp_models" ]; then
  omp_usage=$(fm_run_timed 20 omp usage --provider openai-codex --json 2>/dev/null </dev/null) || omp_usage='{}'
  while IFS= read -r omp_model; do
    omp_capacity=$(fm_omp_codex_capacity "$omp_model" "$omp_usage")
    OMP_POOLS=$(jq -cn --argjson pools "$OMP_POOLS" --arg m "$omp_model" --argjson capacity "$omp_capacity" '$pools + {($m): $capacity}')
  done <<<"$omp_models"
fi

# ---- resolution: declared gates + quota evidence + argmax, all in jq ------------
RESULT=$(jq -n --arg floor "$CONFIDENCE_FLOOR" --argjson lat "$LAT_MS" --arg route "$DISPATCH_ROUTE" --argjson pmap "$PMAP" \
  --argjson omp_pools "$OMP_POOLS" \
  --slurpfile resp "$RESP_FILE" --slurpfile rules "$RULES" --slurpfile quota "$QUOTA" "$FM_QUOTA_ROW_JQ$JEV_MODEL_ID_JQ"'
  ($resp[0]) as $r | ($rules[0]) as $cfg | ($quota[0]) as $q | ($r.selection) as $a |
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def prov($p; $lane): quota_row($q; $p; $lane);
  def rows($p; $lane): (prov($p; $lane) | .quotaSemantics.effectiveAvailability // []);
  def bare($m): ($m | split("/") | last);
  def provider_of($c): ($c.provider // $pmap[$c.harness] // null);
  def lane_of($c): quota_lane($c.harness; $c.model);
  def measured($p; $lane):
    (prov($p; $lane) != null and (["known", "partial"] | index(prov($p; $lane).quotaSemantics.status)) != null);
  def applicable($p; $lane; $m):
    (bare($m)) as $bare |
    [rows($p; $lane)[] | select(
      .scope == "all_models" or .scope == "all_products" or
      ($m != "" and (.scope == ("model:" + $bare) or .scope == ("product:" + $bare)))
    )];
  def floor_state($f; $p; $lane):
    if $f == null then "none"
    elif prov($p; $lane) == null or (measured($p; $lane) | not) then "unknown"
    else [rows($p; $lane)[] | select(.scope == $f.scope)] as $matches
      | if ($matches | length) == 0 or any($matches[]; .status != "known") then "unknown"
        elif any($matches[]; .effectivePercentRemaining < $f.min_percent) then "below"
        else "ok"
        end
    end;
  def evidence($rows):
    $rows | map({scope, status, pct: (.effectivePercentRemaining // null), runway: (.runway.status // null), spendPriority: (.selection.spendPriority // null)});
  def horizon_seconds: (($cfg.task_horizon_minutes // 240) * 60);
  def runway_class($row):
    ($row.runway.status // "unknown") as $s |
    if $s == "through_reset" then "ok"
    elif $s == "projected_exhaustion" and ($row.runway.projectionConfidence // "") == "established"
      and (($row.runway.usableRunwaySeconds | type) == "number") then
      (if $row.runway.usableRunwaySeconds < horizon_seconds then "short" else "ok" end)
    else "warn" end;
  def runway_note($row):
    ($row.runway.status // "unknown") as $s |
    if $s == "projected_exhaustion" then
      "projected_exhaustion at \($row.scope) (usableRunwaySeconds=\($row.runway.usableRunwaySeconds // "unknown") projectionConfidence=\($row.runway.projectionConfidence // "unknown"))"
    else "\($s) at \($row.scope)" end;
  def assess($c; $p; $lane):
    if $c.harness == "omp" and (($c.model // "") | startswith("openai-codex/")) then
      ($omp_pools[$c.model] // {status: "unknown", accounts: []}) as $pool |
      {profile: $c, provider: "codex", capacity: $pool, eligible: ($pool.status != "exhausted"),
       exhausted: ($pool.status == "exhausted"), unranked: true,
       reason: ("OMP pooled Codex capacity " + $pool.status + "; no pool spendPriority")}
      + (if $c.floor != null then {exhausted: false, unknown: true, reason: "OMP pool profile floor is unverifiable"}
         elif $pool.status != "usable" then {unknown: true} else {} end)
    elif $p == null then {profile: $c, eligible: false, reason: "no provider family for harness \($c.harness); declare provider on the profile"}
    elif prov($p; $lane) == null then
      {profile: $c, provider: $p, eligible: true, unranked: true,
       reason: (if any($q.providers[]; .provider == $p)
                then "provider \($p) has no quota row for account \(if $lane == "" then "default" else $lane end)"
                else "provider \($p) not in the quota snapshot" end)}
    else
      (applicable($p; $lane; ($c.model // ""))) as $rows |
      (evidence($rows)) as $bounds |
      (floor_state($c.floor; $p; $lane)) as $profile_floor_state |
      if $profile_floor_state == "below" then
        ([rows($p; $lane)[] | select(
          .scope == $c.floor.scope and
          .effectivePercentRemaining < $c.floor.min_percent
        )] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($floor_row.scope // $c.floor.scope), pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: false, reason: "profile floor \($c.floor.scope) below \($c.floor.min_percent)%"}
      elif any($rows[]; (.runway.status // "") == "exhausted_now") then
        ($rows | map(select((.runway.status // "") == "exhausted_now")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: ($bad.effectivePercentRemaining // null), runway: $bad.runway.status, eligible: false, exhausted: ($profile_floor_state != "unknown"), reason: "runway exhausted_now at \($bad.scope)"}
      elif any($rows[]; .status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0) then
        ($rows | map(select(.status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0)) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: false, exhausted: ($profile_floor_state != "unknown"), reason: "0% remaining at \($bad.scope)"}
      elif (measured($p; $lane) | not) then
        ($rows | first) as $row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($row.scope // null), pct: ($row.effectivePercentRemaining // null), runway: ($row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "provider \($p) unmeasured (\(prov($p; $lane).quotaSemantics.status))"}
      elif ($rows | length) == 0 then
        {profile: $c, provider: $p, bounds: $bounds, eligible: true, unranked: true, unknown: true, reason: "no applicable quota row for provider \($p)"}
      elif $profile_floor_state == "unknown" then
        ([rows($p; $lane)[] | select(.scope == $c.floor.scope)] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: $c.floor.scope, pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "profile floor \($c.floor.scope) is unverifiable: not rankable"}
      elif any($rows[]; .status != "known") then
        ($rows | map(select(.status != "known")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, eligible: true, unranked: true, unknown: true, reason: "quota row \($bad.scope) unknown: not rankable"}
      elif any($rows[]; (.selection.spendPriority | type) != "number") then
        ($rows | map(select((.selection.spendPriority | type) != "number")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: true, unranked: true, reason: "spendPriority missing or non-numeric at \($bad.scope): not rankable"}
      else
        ($rows | min_by(.selection.spendPriority)) as $limiting |
        {profile: $c, provider: $p, bounds: $bounds, scope: $limiting.scope, pct: $limiting.effectivePercentRemaining,
         spendPriority: $limiting.selection.spendPriority, runway: $limiting.runway.status, eligible: true, reason: "ok"}
      end
    end;
  def evaluate($c):
    (provider_of($c)) as $p | (lane_of($c)) as $lane |
    (assess($c; $p; $lane)) as $base |
    (if $p == null then [] else applicable($p; $lane; ($c.model // "")) end) as $rows |
    ($base.eligible and (($base.unranked // false) | not)) as $ranked |
    ($c.harness == "omp" and $p == "codex") as $pooled |
    ([$rows[] | select(runway_class(.) != "ok") | runway_note(.)]) as $risks |
    any($rows[]; runway_class(.) == "short") as $short |
    if $pooled then $base + {pct: ($base.capacity.bestAccountHeadroom // null)}
    elif $ranked and ($risks | length) > 0 then
      $base + {warning: ($risks | join("; ")), short: $short}
    else $base end;
  def rule_at($c):
    if ($c | test("^rule_[1-9][0-9]*$")) then
      ($c | ltrimstr("rule_") | tonumber) as $n |
      if $n <= (($cfg.rules // []) | length) then $cfg.rules[$n - 1] else null end
    else null end;
  def declared_confidence($c): rule_at($c) as $x | $x != null and ($x | has("min_confidence"));
  def confidence_floor($c): if declared_confidence($c) then rule_at($c).min_confidence else ($floor | tonumber) end;
  # The dispatch outcome one option selects: everything $sel below reads from a
  # rule (or from the default array), minus the human-readable `when` text.
  # Equal-support rules with equal outcomes need no arbitrary tie decision.
  # Profile order never changes the ranking.
  def outcome($c):
    if $c == "default" then
      {use: (profiles($cfg.default // null) | map(tojson) | sort), filtered: ($cfg.default_filtered // []),
       approval: null, floor: null, select: null, fallback: ($cfg.default_fallback // [])}
    else
      rule_at($c) as $x |
      if $x == null then null
      else {use: (profiles($x.use) | map(tojson) | sort), filtered: ($x.filtered // []), approval: ($x.approval // null),
            floor: ($x.floor // null), select: ($x.select // null), fallback: ($x.fallback // [])} end
    end;
  # Independent predicate supports are not mutually exclusive probabilities.
  # Do not add them, even when two rules happen to select identical profiles.
  ($a.choice) as $picked |
  (confidence_floor($picked)) as $picked_floor |
  ($a.support[$picked]) as $shown_p |
  any($a.support | to_entries[]; .key != $picked and .value == $shown_p and outcome(.key) != outcome($picked)) as $top_tie |
  (if $top_tie or $shown_p >= $picked_floor then {below: false}
   elif (declared_confidence($picked) | not) then {below: true, global: true}
   else
     ([$a.support | to_entries[] | select(.key != $picked and .value >= confidence_floor(.key))]
       | sort_by(-.value)) as $ok |
     if ($ok | length) == 0 then {below: true, why: "no other option clears its own floor"}
     elif any($ok[]; .value == $ok[0].value and outcome(.key) != outcome($ok[0].key)) then {below: true, why: "runner-up tie"}
     else {below: true, to: $ok[0].key, p: $ok[0].value, to_floor: confidence_floor($ok[0].key)} end
   end) as $fb |
  (if $fb.to then $fb.to else $picked end) as $choice |
  (rule_at($choice)) as $rule |
  (if $rule == null then "none"
   elif $rule.floor.provider == "codex" and any(profiles($rule.use)[]; .harness == "omp" and (.model // "" | startswith("openai-codex/")))
   then "unknown" else floor_state($rule.floor; $rule.floor.provider; "") end) as $rule_floor_state |
  (if $rule == null then profiles($cfg.default // null)
   else profiles($rule.use)
   end) as $answer_use |
  {source: "default", use: profiles($cfg.default // null), filtered: ($cfg.default_filtered // [])} as $default_sel |
  (if $rule == null then $default_sel + {note: "no rule matched"}
   elif ($rule.approval // "") == "captain" then {source: $choice, escalate: "rule requires the captain'"'"'s explicit approval before dispatch"}
   elif $rule_floor_state == "unknown" then {source: $choice, escalate: "rule \($choice) floor \($rule.floor.provider)/\($rule.floor.scope) is unverifiable"}
   elif $rule_floor_state == "below"
     then $default_sel + {note: "rule \($choice) floor \($rule.floor.scope) below \($rule.floor.min_percent)%: fall through to default"}
   else {source: $choice, use: profiles($rule.use), filtered: ($rule.filtered // []), note: "rule matched"} end) as $sel |
  def when_of($c): (if rule_at($c) == null then "No listed rule applies to this task." else rule_at($c).when end | .[0:60]);
  {
    model: ($r.model | jev_model_id), latency_ms: $lat, tokens: ($r.usage // null),
    choice: $picked, rule: $picked, selected: $sel.source, floor: $picked_floor,
    dispatch_rule: (if $sel.source == null then null
      elif $sel.source == "default" then (if (($cfg.default_fallback // []) | length) > 0 then "default" else null end)
      elif ((rule_at($sel.source).fallback // []) | length) > 0 then $sel.source else null end),
    rule_when: when_of($picked),
    dispatch_route: $route,
    confidence: $a.confidence, support: $a.support, routing: $r.route
  }
  + (if $fb.to then {fallback: "\($choice) (\(when_of($choice))) support \($fb.p) clears its floor \($fb.to_floor); \($picked) support \($shown_p) is below its floor \($picked_floor)"} else {} end)
  as $ev |
  if $r.route.escalate then $ev + {status: "escalate", reason: $r.route.escalate, candidates: ($answer_use | map(evaluate(.)))}
  elif $top_tie then
    $ev + {status: "ambiguous", reason: "conflicting rule support tie", candidates: ($answer_use | map(evaluate(.)))}
  elif $fb.below and $fb.global then
    $ev + {status: "ambiguous", reason: "support \($shown_p) below floor \($floor)", candidates: ($answer_use | map(evaluate(.)))}
  elif $fb.below and ($fb.to | not) then
    $ev + {status: "ambiguous", reason: "\($picked) support \($shown_p) below its floor \($picked_floor); \($fb.why)", candidates: ($answer_use | map(evaluate(.)))}
  elif $sel.escalate then
    $ev + {status: "escalate", reason: $sel.escalate, candidates: ($answer_use | map(evaluate(.)))}
  elif ($sel.use | length) == 0 and ($sel.filtered | length) > 0 then
    $ev + {status: "escalate", reason: "every \($sel.source) profile was filtered out: \([$sel.filtered[].reason] | unique | join("; "))", note: $sel.note,
      candidates: ($sel.filtered | map({profile, eligible: false, reason}))}
  elif ($sel.use | length) == 0 then $ev + {status: "escalate", reason: "no profiles configured for \($sel.source)", note: $sel.note, candidates: []}
  else
    ($sel.use | map(evaluate(.))) as $raw |
    def parts:
      (if .capacity then .pct else ([.bounds[]?.pct | select(type == "number")] | min) end) as $headroom |
      {headroom: (if ($headroom | type) == "number" and $headroom > 0 and $headroom <= 100 then $headroom / 100 else null end),
       spend: (if (.spendPriority | type) == "number" then 0.5 + .spendPriority / (2 * (1 + (.spendPriority | fabs))) else null end)};
    ($raw | map(. + {quota_parts: parts})) as $parts |
    ([$parts[] | select(.eligible and ((.unknown // false) | not) and
      ((.unranked // false | not) or (.capacity.status == "usable" and (.quota_parts.headroom | type) == "number")))]) as $viable |
    {headroom: 0.6, spend: 0.3} as $weights |
    ([$weights | keys[] | . as $key | select(($viable | length) > 0 and all($viable[]; (.quota_parts[$key] | type) == "number"))]) as $common |
    ($common | map($weights[.]) | add // 0) as $denominator |
    ($parts | map(. as $c | . + {quota_weights: $weights, quota_common: $common,
      quota_score: (if .eligible and ($viable | index($c)) != null and $denominator > 0 then
        ([$common[] | . as $key | $c.quota_parts[$key] * $weights[$key]] | add) / $denominator
        else null end)})) as $cands |
    ([$cands[] | select(.profile.cheap and .eligible and ((.short // false) | not) and
      (((.quota_score | type) == "number" and (.quota_parts.headroom | type) == "number") or
       (.capacity.status == "usable" and (.unknown // false | not))))]) as $cheap |
    (if $r.route.model.model == "fast" and ($cheap | length) > 0 then $cheap else $cands end) as $set |
    ($cands | map(. as $c | . + {comparison_member: (($set | index($c)) != null)})) as $annotated |
    ([$set[] | select((.quota_score | type) == "number")]) as $elig |
    if ([$set[] | select(.eligible)] | length) == 1 and
       any($set[]; .eligible and .capacity.status == "usable" and (.unknown // false | not))
    then $ev + {status: "clear", note: $sel.note, candidates: $annotated, chosen: ($set[] | select(.eligible))}
    elif ($elig | length) == 0 then
      $ev + {status: "escalate", reason: "no rankable eligible candidate", note: $sel.note, candidates: $cands}
    else
      ($elig | max_by(.quota_score)) as $top |
      ([$elig[] | select(.quota_score == $top.quota_score)]) as $ties |
      # spendPriority remains the final ranker only when the tied scalars exist
      # for every candidate; absent pool economics are never treated as zero.
      (if ($ties | length) > 1 and all($ties[]; (.spendPriority | type) == "number") then
        ($ties | max_by(.spendPriority)) as $best | [$ties[] | select(.spendPriority == $best.spendPriority)]
        else $ties end) as $final |
      if ($final | length) > 1 then
        $ev + {status: "escalate", reason: "genuine quota evidence tie", note: $sel.note, candidates: $cands}
      elif $final[0].short then
        $ev + {status: "escalate", reason: "highest-ranked candidate \($final[0].profile.harness):\($final[0].profile.model // "-") has established runway shorter than the \(horizon_seconds / 60)-minute task horizon; completion is not proven", note: $sel.note, candidates: $cands}
      else $ev + {status: "clear", note: $sel.note, candidates: $annotated, chosen: $final[0]} end
    end
  end') || emit_error "resolution failed"

# Only proven exhaustion activates a declared stand-in. Confidence, approval,
# malformed configuration, unknown headroom, and floors retain their decisions.
if jq -e '.status == "escalate" and .reason == "no rankable eligible candidate" and
  (.candidates | length) > 0 and all(.candidates[]; .exhausted == true)' <<<"$RESULT" >/dev/null; then
  dispatch_rule=$(jq -r '.dispatch_rule // ""' <<<"$RESULT")
  primary=$(jq -c '.candidates[0].profile' <<<"$RESULT")
  fallbacks=$(fm_dispatch_fallbacks "$MODEL_CONFIG" "$dispatch_rule" "$(jq -r .harness <<<"$primary")" \
    "$(jq -r '.model // ""' <<<"$primary")" "$(jq -r '.effort // ""' <<<"$primary")" "$RULES") || emit_error "invalid fallback configuration"
  if selected=$(fm_dispatch_select "$CONFIG" "$dispatch_rule" "$primary" "$(jq -c .fallback <<<"$fallbacks")" '{"status":"exhausted","reason":"captured primary capacity"}' "$MODEL_CONFIG" "$DISPATCH_ROUTE" 2>/dev/null); then
    if [ "$(jq -r .switched <<<"$selected")" = true ]; then
      RESULT=$(jq -c --argjson selected "$selected" '.status = "clear" | del(.reason) |
        .fallback = "primary capacity exhausted; declared model-matrix fallback" |
        .chosen = {profile: $selected.profile, capacity: $selected.capacity, eligible: true} |
        .candidates |= map(.comparison_member = false) |
        .candidates += [(.chosen + {comparison_member: true})]' <<<"$RESULT")
    fi
  fi
fi
CHOSEN=$(jq -r '.chosen.profile | select(.model) | [.harness, .model] | @tsv' <<<"$RESULT") || emit_error "resolution failed"
if [ -n "$CHOSEN" ] && [ -e "$MODEL_CONFIG/model-index.json" ]; then
  IFS=$'\t' read -r chosen_harness chosen_model <<<"$CHOSEN"
  chosen_account=$(fm_worker_account_resolve "$chosen_harness" "$CONFIG") \
    || emit_error "worker account pin for $chosen_harness does not resolve"
  chosen_context=selected
  if [ "$chosen_harness" = claude ] && { [ -e "$CONFIG/claude-launcher" ] || [ -L "$CONFIG/claude-launcher" ]; }; then
    chosen_context=unavailable
  fi
  FM_CONFIG_OVERRIDE="$MODEL_CONFIG" fm_worker_account_check_entry "$chosen_account" \
    "$SCRIPT_DIR/fm-model-index.sh" "$chosen_harness" "$chosen_model" "$chosen_context" \
    || emit_error "model index: chosen $chosen_harness model $chosen_model failed its catalog check"
fi

TEXT=$(jq -r '
  def flat: tostring | gsub("[\t\r\n]"; " ");
  def show($value): ($value // "-") | flat;
  def shell_arg: flat | @sh;
  "dispatch-resolve:",
  "  status: \(.status | flat)",
  "  model: \(show(.model))   latency_ms: \(show(.latency_ms))   tokens: \(show(.tokens.input_tokens))/\(show(.tokens.output_tokens))",
  "  rule: \(.rule | flat) (\(.rule_when | flat))   confidence: \(.confidence | flat)",
  "  support: \([.support | to_entries[] | "\(.key | flat)=\(.value | flat)"] | join(" "))",
  "  routing: \(.routing | tojson | flat)",
  (if .fallback then "  fallback: \(.fallback | flat)" else empty end),
  (if .reason then "  reason: \(.reason | flat)" else empty end),
  (if .note then "  note: \(.note | flat)" else empty end),
  (.candidates[]? | "  candidate: \(.profile.harness | flat):\(show(.profile.model))"
      + (if .provider then "  provider=\(.provider | flat)" else "" end)
      + (if .scope then "  scope=\(.scope | flat)  remaining=\(show(.pct))%  spendPriority=\(show(.spendPriority))  runway=\(show(.runway))" else "" end)
      + (if .capacity then "  pool=" + (.capacity | tojson | flat) else "" end)
      + (if .quota_parts then "  quota_score=\(show(.quota_score))  parts=" + (.quota_parts | tojson | flat)
          + "  weights=" + (.quota_weights | tojson | flat) + "  common=" + (.quota_common | tojson | flat) else "" end)
      + (if (.bounds // [] | length) > 1 then "  bounds=" + ([.bounds[] | "\(.scope | flat):\(show(.pct))%/\((.runway // .status) | flat)"] | join(",")) else "" end)
      + "  -> " + (if .unranked and .eligible and (.quota_score | type) == "number" then "eligible, quota-scored; economic rank unknown: \(.reason | flat)"
          elif .unranked and .eligible then "eligible, unranked: \(.reason | flat): disclosed uncertainty" elif .eligible then "eligible" else "not eligible: \(.reason | flat)" end)
      + (if .warning then " [warning: \(.warning | flat)]" else "" end)),
  (if .chosen then "  profile: --harness \(.chosen.profile.harness | shell_arg)"
      + (if .chosen.profile.model then " --model \(.chosen.profile.model | shell_arg)" else "" end)
      + (if .chosen.profile.effort then " --effort \(.chosen.profile.effort | shell_arg)" else "" end)
      + (if .dispatch_rule then " --dispatch-rule \(.dispatch_rule | shell_arg) --dispatch-route \(.dispatch_route | shell_arg)" else "" end) else empty end)' <<<"$RESULT") || emit_error "output rendering failed"
STATUS=$(jq -r '.status' <<<"$RESULT") || emit_error "status rendering failed"
PROFILE=$(jq -c 'if .chosen then .chosen.profile | {harness, model: (.model // null), effort: (.effort // null)} else null end' <<<"$RESULT") \
  || emit_error "profile rendering failed"
record_task "$STATUS" "$PROFILE" || emit_error "could not record the dispatch resolution"
log_result "$STATUS" "$(jq -r '.reason // ""' <<<"$RESULT")" "$RESULT"
printf '%s\n' "$TEXT"
emit_telemetry
run_shadow "$(jq -r '.status' <<<"$RESULT")" "$(jq -r '.reason // ""' <<<"$RESULT")"
exit 0
