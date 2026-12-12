#!/usr/bin/env bash
# fm-spawn-harness-launch-lib.sh - harness binary discovery, launch templates,
# model/effort/dir flag builders, and secondmate home validation for bin/fm-spawn.sh.
#
# Extracted from bin/fm-spawn.sh with zero behavioral changes so source-aware
# ShellCheck stays under its per-root memory cap.

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}
model_flag_for_harness() {
  local harness=$1 model=$2
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$harness" in
  claude | codex | opencode | pi | pi-signed | grok | kimi | cursor | gemini | muse | rovo | omp | agy | devin)
    printf -- '--model %s ' "$(shell_quote "$model")"
    ;;
  esac
}

resolve_pi_executable() {
  local candidate dir
  candidate=$(type -P -- "$1" 2>/dev/null) || return 1
  [ -x "$candidate" ] || return 1
  case "$candidate" in
  /*) printf '%s\n' "$candidate" ;;
  *)
    dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s\n' "$dir" "$(basename "$candidate")"
    ;;
  esac
}

# Pi's CLI surface is version-dependent, so probe the resolved executable's help
# before composing the optional regular-TUI flag. An absent or inconclusive probe
# omits the flag so older Pi versions can still spawn.
pi_supports_tui_mode() {
  local executable=$1 help
  help=$("$executable" --help 2>&1) || return 1
  grep -Eq -- '(^|[[:space:]])--tui-mode([[:space:]=]|$)' <<<"$help"
}

# Same help-probe shape as pi_supports_tui_mode for the session-scoped project
# trust flag. A seeded secondmate home carries tracked .pi/extensions that gate
# Pi behind "Trust project folder?" on first launch; --approve trusts that
# launch cwd for the run without rewriting ~/.pi/agent/trust.json.
pi_supports_approve() {
  local executable=$1 help
  help=$("$executable" --help 2>&1) || return 1
  # Pi prints "--approve, -a"; allow comma (and any non-token char) after the name.
  grep -Eq -- '(^|[[:space:]])--approve([^[:alnum:]_-]|$)' <<<"$help"
}

# MODEL_CATALOG_READ is the normalized harness catalog this spawn has already
# read, an empty catalog when that read failed, and empty when no read happened.
# The model validators below and the model-index check fill it, so the
# freshness check compares against it instead of reading the harness again.
MODEL_CATALOG_READ=
hold_model_catalog() { # <harness> <raw-listing>
  MODEL_CATALOG_READ=$(printf '%s\n' "$2" | fm_model_catalog_normalize "$1" 2>/dev/null) || MODEL_CATALOG_READ=
  [ -n "$MODEL_CATALOG_READ" ] || MODEL_CATALOG_READ='{"models":[]}'
}

# omp pre-launch validation for non-index-entry literals. `omp models --json`
# (omp 18.1.11) prints
# {"models":[{"provider","id","selector":"<provider>/<id>",...}]} for built-in and
# auto-discovered providers only; it never lists a provider an extension
# registers at runtime (claude-bridge is the verified example), so the check is
# scoped exactly to what the listing can prove: a <provider>/<id> whose provider
# IS listed must be listed too, a provider the listing does not know passes
# through with a notice, a bare fuzzy pattern is omp's own matcher's job, and an
# unreadable listing establishes nothing (harness-adapters model-and-effort.md).
omp_model_validate() { # <omp-bin> <model>
  local bin=$1 model=$2 provider verdict listing
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$model" in */*) ;; *) return 0 ;; esac
  provider=${model%%/*}
  listing=$(omp_models_listing "$bin")
  hold_model_catalog omp "$listing"
  verdict=$(omp_catalog_verdict "$listing" "$model")
  case "$verdict" in
  listed | unreadable) return 0 ;;
  unknown-provider)
    echo "notice: omp provider '$provider' is not in 'omp models --json' (extension-registered providers are never listed); launching '$model' unvalidated" >&2
    return 0
    ;;
  esac
  echo "error: omp model '$model' is not listed by 'omp models --json' although provider '$provider' is; choose a listed <provider>/<id> or omit --model" >&2
  return 1
}

# The raw `omp models --json` listing, or nothing when it cannot be read or
# jq is not there to read it.
omp_models_listing() { # <omp-bin>
  local listing
  command -v jq >/dev/null 2>&1 || return 0
  # shellcheck source=bin/fm-duration-lib.sh
  . "$SCRIPT_DIR/fm-duration-lib.sh"
  # shellcheck disable=SC2016 # Positional expansion belongs to the child.
  listing=$(OMP_SKIP_SETUP=1 fm_duration_timed model-catalog.omp 0 sh -c 'exec "$@" 2>/dev/null' sh "$1" models --json) || return 0
  printf '%s\n' "$listing"
}

# Shared catalog verdict for a <provider>/<id> selector against that listing,
# printed on stdout: listed, unlisted (provider listed, id not),
# unknown-provider, or unreadable (no jq, no listing, or an empty one - which
# establishes nothing).
omp_catalog_verdict() { # <listing> <provider/id>
  local listing=$1 model=$2 provider providers
  providers=$(printf '%s' "$listing" | jq -r '.models[]?.provider // empty' 2>/dev/null | sort -u) || { echo unreadable; return 0; }
  [ -n "$providers" ] || { echo unreadable; return 0; }
  provider=${model%%/*}
  if ! grep -qxF -- "$provider" <<<"$providers"; then
    echo unknown-provider
  elif printf '%s' "$listing" | jq -e --arg m "$model" '.models[]? | select(.selector == $m)' >/dev/null 2>&1; then
    echo listed
  else
    echo unlisted
  fi
}

# Read YAML directly: `omp config get` can layer project settings and initialize
# writable Settings, so it is not a read-only global-file probe. The header
# owns the default-role admission contract and points to its regression suite.
omp_default_role_validate() {
  local bin=$1 model=$2 raw=${3:-} agent_dir=${4:-} role selector verdict remedy model_flag dependency raw_model
  if [ -n "$raw" ]; then
    model_flag=$(model_flag_for_harness omp "$model")
    raw=${raw//__MODELFLAG__/$model_flag}
    dependency=$(node --input-type=module - "$SCRIPT_DIR/fm-arm-command-policy.mjs" "$raw" 2>/dev/null <<'JS'
import { pathToFileURL } from "node:url";
const { Lexer } = await import(pathToFileURL(process.argv[2]).href);
class LaunchLexer extends Lexer {
  readWord() {
    const start = this.index;
    const word = super.readWord();
    if (word) word.source = this.source.slice(start, this.index);
    return word;
  }
}
const { tokens, error } = new LaunchLexer(process.argv[3]).tokenize();
const readableToken = token => token.type === "word"
  ? /^(?:[A-Za-z0-9_./:=,@%+-]|\x27[^\x27]*\x27|\x22[^\x22\x24\x60\\]*\x22)+$/.test(token.source)
  : token.type === "redir" && [">", ">>", "<", "<>", ">&", "<&"].includes(token.value);
if (error) process.exit(1);
const readable = tokens.every(readableToken);
const words = [];
for (let i = 0; i < tokens.length; i++) {
  const token = tokens[i];
  if (token.type === "redir") {
    if (!token.inlineTarget) i++;
    continue;
  }
  words.push(token);
}
let i = 0;
let agentDir = "";
let certain = true;
while (/^[A-Za-z_][A-Za-z0-9_]*=/.test(words[i]?.value || "")) {
  const word = words[i++];
  if (!/^[A-Za-z_][A-Za-z0-9_]*=/.test(word.source)) certain = false;
  if (word.value.startsWith("PI_CODING_AGENT_DIR=")) {
    agentDir = word.value.slice("PI_CODING_AGENT_DIR=".length);
  }
  if (/^(OMP_PROFILE|PI_PROFILE)=.+/.test(word.value)) certain = false;
}
if (!/(^|\/)omp$/.test(words[i]?.value || "")) certain = false;
let pinned = false;
const models = [];
const literalToken = token => token?.type === "word" && token.literal && !token.unquotedExpansion;
const operandOptions = new Set([
  "--smol", "--slow", "--goal", "--prewalk-into", "--plan-yolo-into",
  "--provider", "--api-key", "--system-prompt", "--system-prompt-template",
  "--append-system-prompt", "--profile", "--alias", "--cwd", "--mode", "--config",
  "--add-dir", "--session-dir", "--models", "--tools", "--thinking", "--service-tier",
  "--hook", "--extension", "-e", "--skills", "--export", "--max-time",
  "--approval-mode", "--plugin-dir", "--prompt",
]);
for (i++; i < words.length; i++) {
  if (words[i].type !== "word" || words[i].value === "--") break;
  if (!literalToken(words[i])) continue;
  const option = words[i].value;
  if (option === "--profile" || option.startsWith("--profile=")) certain = false;
  if (/^--model=.+/.test(option)) {
    pinned = true;
    models.push(option.slice("--model=".length));
  } else if ((option === "--model" || option === "-m") && words[i + 1]?.type === "word") {
    pinned = true;
    if (literalToken(words[i + 1])) models.push(words[i + 1].value);
    i++;
  } else if (operandOptions.has(option) && words[i + 1]?.type === "word") {
    i++;
  } else if (["--plan", "--resume", "--restore", "-r"].includes(option)
      && words[i + 1]?.type === "word" && !words[i + 1].value.startsWith("-")) {
    i++;
  }
}
if (!readable || !certain || !agentDir.startsWith("/") || /[\n\r]/.test(agentDir)) agentDir = "";
process.stdout.write(JSON.stringify({ pinned, agentDir, models }));
JS
    ) || return 0
    while IFS= read -r raw_model; do
      fm_omp_api_billing_route_check "$raw_model" || return 1
    done < <(printf '%s' "$dependency" | jq -r '.models[]' 2>/dev/null)
    agent_dir=$(printf '%s' "$dependency" | jq -r '.agentDir' 2>/dev/null) || return 0
    [ "$(printf '%s' "$dependency" | jq -r '.pinned' 2>/dev/null)" = false ] || return 0
  else
    { [ -z "$model" ] || [ "$model" = default ]; } || return 0
  fi
  [ -z "${OMP_PROFILE:-}" ] && [ -z "${PI_PROFILE:-}" ] || return 0
  [ -n "$agent_dir" ] || return 0
  role=$(ruby -ryaml -e '
config = YAML.safe_load(File.read(File.expand_path(ARGV.fetch(0))), aliases: true)
config = {} if config.nil?
exit 1 unless config.is_a?(Hash)
roles = config["modelRoles"]
roles = {} if roles.nil?
exit 1 unless roles.is_a?(Hash)
role = roles["default"]
exit 1 unless role.nil? || role.is_a?(String)
print role.to_s
' "$agent_dir/config.yml" 2>/dev/null) || return 0
  remedy="pass --model <provider>/<id> (or a dispatch profile) so this launch stops depending on the shared default, or restore the Default role in omp with /model"
  if [ -z "$role" ]; then
    echo "error: omp modelRoles.default is not set in the shared omp config, so an omp launch with no --model would silently run on the first model with credentials (a free-tier model that answers HTTP 429); $remedy" >&2
    return 1
  fi
  selector=$role
  case "$role" in
  *:off | *:minimal | *:low | *:medium | *:high | *:xhigh | *:max | *:auto) selector=${role%:*} ;;
  esac
  case "$selector" in */*) ;; *) return 0 ;; esac
  python3 "$SCRIPT_DIR/fm-dsh.py" check omp "$selector" || return 1
  verdict=$(omp_catalog_verdict "$(PI_CODING_AGENT_DIR="$agent_dir" omp_models_listing "$bin")" "$selector")
  case "$verdict" in
  unknown-provider)
    echo "notice: omp provider '${selector%%/*}' is not in 'omp models --json' (extension-registered providers are never listed); launching '$role' unvalidated" >&2
    ;;
  unlisted)
    echo "error: omp modelRoles.default '$role' is not listed by 'omp models --json' although provider '${selector%%/*}' is, so an omp launch with no --model would silently run on the first model with credentials (a free-tier model that answers HTTP 429); $remedy" >&2
    return 1
    ;;
  esac
  return 0
}

secondmate_registry_value() {
  secondmate_registry_field "$DATA/secondmates.md" "$1" "$2"
}

resolve_kimi_binary() {
  local candidate dir fallback
  candidate=$(command -v kimi 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
    /*)
      printf '%s\n' "$candidate"
      return 0
      ;;
    *)
      dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
      if [ -n "$dir" ]; then
        printf '%s/%s\n' "$dir" "$(basename "$candidate")"
        return 0
      fi
      ;;
    esac
  fi
  fallback="${HOME:-}/.kimi-code/bin/kimi"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: kimi executable not found; searched PATH for 'kimi' and fallback '$fallback'" >&2
  return 1
}

resolve_muse_binary() {
  local candidate dir
  candidate=$(command -v muse 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
    /*)
      printf '%s\n' "$candidate"
      return 0
      ;;
    *)
      dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
      if [ -n "$dir" ]; then
        printf '%s/%s\n' "$dir" "$(basename "$candidate")"
        return 0
      fi
      ;;
    esac
  fi
  echo "error: muse executable not found on PATH; install Muse Code or select a different verified harness" >&2
  return 1
}

resolve_rovo_binary() {
  local candidate dir fallback
  candidate=$(command -v rovo 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
    /*)
      printf '%s\n' "$candidate"
      return 0
      ;;
    *)
      dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
      if [ -n "$dir" ]; then
        printf '%s/%s\n' "$dir" "$(basename "$candidate")"
        return 0
      fi
      ;;
    esac
  fi
  fallback="${HOME:-}/.local/bin/rovo"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: rovo executable not found; searched PATH for 'rovo' and fallback '$fallback'" >&2
  return 1
}

# muse_credential_present: 0 when a launched muse pane can reach its provider
# without an interactive login. muse offers exactly two credential paths
# (verified, muse 0.1.0-R708.1): the META_API_KEY environment variable, which
# always takes priority, and a stored credential written by `muse auth set` or
# `muse login` into <config>/muse/auth.json. This is a PREFLIGHT rather than a
# rendered-screen check because an unauthenticated pane does not exit - it sits
# on an OAuth device-code prompt ("Sign in at this page ... Waiting for
# approval...") waiting for a human who is not there, which would look to
# supervision like a wedged worker rather than a missing credential.
muse_worker_meta_api_key_present() {
  local session worker_env
  case $'\n'"$LAUNCH_ENV_NAMES"$'\n' in
  *$'\nMETA_API_KEY\n'*) ;;
  *) return 1 ;;
  esac
  # shellcheck disable=SC2153 # Global BACKEND from bin/fm-spawn.sh.
  [ "$BACKEND" = tmux ] || return 1
  if [ -n "${TMUX:-}" ]; then
    session=$(tmux display-message -p '#S' 2>/dev/null) || return 1
  else
    tmux has-session -t firstmate 2>/dev/null || return 1
    session=firstmate
  fi
  worker_env=$(tmux show-environment -t "$session" META_API_KEY 2>/dev/null) || return 1
  case "$worker_env" in
  META_API_KEY=?*) return 0 ;;
  esac
  return 1
}

muse_credential_present() {
  local auth=$1
  [ -s "$auth" ] || muse_worker_meta_api_key_present
}

# relaunch_resume_args: the launch arguments that keep a RELAUNCH bound to the
# agent session this endpoint's runtime already reports, so the runtime's own
# status authority survives the replacement.
#
# Why this exists, and why it is relaunch-only: some runtimes bind a pane's
# agent status to one session identity and ignore reports carrying another (the
# defect fixed 2026-09-21 for Herdr-backed Pi workers - docs/herdr-backend.md
# "Agent status authority and relaunch"). A fresh replacement session is
# exactly such a report, so the pane freezes at the previous agent's last
# reported state. Passing the SAME session back to the replacement keeps that
# identity, and the authority with it; no fresh spawn needs this because nothing
# is bound yet.
#
# The reference is read from the endpoint's own runtime record, never guessed
# from what looks recent, and only for an adapter with a verified resume form
# whose own agent label reported it
# (bin/fm-control-lib.sh's fm_control_relaunch_resume_flag owns both rules, and
# bin/backends/herdr.sh's fm_backend_herdr_pane_agent_session_ref owns the
# read). Every other combination prints nothing, so the launch stays exactly
# what it was before this existed: a fresh session.
#
# Prints the arguments with the single leading space that appends them to the
# launch line, so an empty result leaves every other launch byte-identical.
#
# Only the Herdr backend is asked: it is the one adapter whose runtime records a
# per-pane agent session, and on every other backend the pane carries no such
# identity for a replacement to preserve. An unreadable registration - no
# agent, a stale one, a malformed reference - degrades to that same
# fresh-session launch rather than refusing, because nothing here is a safety
# property; it preserves a display and supervision signal.
relaunch_resume_args() {  # <harness> <backend> <target>
  local harness=${1-} backend=${2-} target=${3-} identity agent ref flag
  [ "$backend" = herdr ] || return 0
  [ -n "$target" ] || return 0
  fm_backend_herdr_parse_target "$target" || return 0
  identity=$(fm_backend_herdr_pane_agent_session_ref "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE") || return 0
  agent=${identity%%$'\t'*}
  ref=${identity#*$'\t'}
  flag=$(fm_control_relaunch_resume_flag "$harness" "$agent") || return 0
  [ -n "$flag" ] && [ -n "$ref" ] || return 0
  printf -- ' %s %s' "$flag" "$(shell_quote "$ref")"
}


effort_flag_for_harness() {
  local harness=$1 effort=$2 model=${3:-}
  [ -n "$effort" ] && [ "$effort" != default ] || return 0
  case "$harness" in
  claude)
    case "$effort" in
    low | medium | high | xhigh | max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  codex)
    # The installed codex config schema uses model_reasoning_effort. The
    # installed model catalog supports max for gpt-5.6-luna; keep that level
    # scoped to the model whose catalog entry advertises it.
    case "$effort" in
    low | medium | high | xhigh) printf -- '-c %s ' "$(shell_quote "model_reasoning_effort=\"$effort\"")" ;;
    max)
      [ "$model" = gpt-5.6-luna ] || return 0
      printf -- '-c %s ' "$(shell_quote 'model_reasoning_effort="max"')"
      ;;
    esac
    ;;
  grok)
    # grok exposes both --effort and --reasoning-effort; firstmate's profile
    # axis is the reasoning knob. As of grok 0.2.99, --reasoning-effort accepts
    # only low|medium|high and rejects both xhigh and max, so omit those rather
    # than passing a known-bad value.
    case "$effort" in
    low | medium | high) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  agy)
    # agy 1.2.0 --effort accepts exactly low|medium|high, so xhigh and max are
    # omitted rather than passed as known-bad values (record-and-omit).
    case "$effort" in
    low | medium | high) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  pi | pi-signed)
    # Pi accepts the full shared effort vocabulary, including max, through
    # its --thinking flag.
    case "$effort" in
    ultra)
      "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
      printf -- '--codex-effort %s ' "$(shell_quote ultra)"
      ;;
    low | medium | high | xhigh | max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  omp)
    # omp 18.1.11 --thinking accepts off|minimal|low|medium|high|xhigh|max|auto,
    # a superset of the shared vocabulary, so every level maps straight across.
    case "$effort" in
    low | medium | high | xhigh | max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  opencode)
    # opencode's interactive `opencode --prompt` launch has no effort flag
    # (`opencode run --variant` is a different, non-interactive mode). Its
    # config schema (opencode 1.18.32, `opencode debug config` / config.json)
    # carries per-model reasoning effort as agent.<name>.variant, "Default model
    # variant for this agent (applies only when using the agent's configured
    # model)", so the effort rides the OPENCODE_CONFIG_CONTENT JSON the launch
    # already writes: the default build agent is pinned to the resolved model
    # and the effort named as its variant, which OpenCode resolves against that
    # model's own variant list. Those lists are per-provider (anthropic/* expose
    # high|max, openai/* expose low|medium|high|xhigh), so emit the variant only
    # when the resolved model's provider is known to expose that effort; any
    # other provider, or an effort outside its family's list, keeps the
    # permission-only launch and omits the variant (record-and-omit, as codex
    # and grok do). Without a resolved model the variant has nothing to key to
    # and is likewise omitted. The fragment lands inside the launch's
    # single-quoted assignment, so a literal quote in the model id must close and
    # reopen that quoting.
    [ -n "$model" ] && [ "$model" != default ] || return 0
    case "${model%%/*}:$effort" in
    anthropic:high | anthropic:max) ;;
    openai:low | openai:medium | openai:high | openai:xhigh) ;;
    *) return 0 ;;
    esac
    local model_json
    model_json=$(json_escape "$model")
    model_json=${model_json//\'/\'\\\'\'}
    printf ',"agent":{"build":{"model":"%s","variant":"%s"}}' "$model_json" "$effort"
    ;;
  muse)
    # muse 0.1.0-R708.1 --reasoning-effort accepts none|minimal|low|medium|
    # high|xhigh|ultra and defaults to high, so low..xhigh map straight across.
    # ultra is muse's max-CLASS level, so firstmate's max maps onto it - but
    # only ever as an EXPLICIT captain choice, never as a fallback, because
    # the harness-adapters skill forbids selecting max without captain preference and
    # the omitted effort here leaves muse on its own high default. muse's extra
    # none/minimal levels sit below firstmate's shared vocabulary and are
    # deliberately unreachable rather than remapped onto low.
    case "$effort" in
    low | medium | high | xhigh) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
    max) printf -- '--reasoning-effort %s ' "$(shell_quote ultra)" ;;
    esac
    ;;
    # rovo has no --effort flag on `run`; its effort mapping rides
    # --config-override, but that flag is single-value (see
    # rovo_config_override_flag below) so it is built there, merged with the
    # mandatory allowedExternalPaths grant, rather than here.
    # kimi provider catalogs expose supported and default effort values, but a
    # launch flag and mapping have not been live-verified; the requested axis
    # stays in task metadata but never reaches the launch command. Cursor encodes
    # effort in model ids such as cursor-grok-4.5-high, so it also receives no
    # separate effort flag.
  esac
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# rovo confines every file-tool operation (open_files, create_file, grep, ...)
# to its worktree by default; toolPermissions.allowedExternalPaths
# (~/.rovo/config.yml) is the only lift, and it must be granted at launch
# through --config-override since there is no per-session escalation once
# the process is running. rovo's bash tool is NOT covered by this grant and
# stays confined to the worktree regardless (confirmed live) - the standard
# crewmate flow's literal `echo ... >> status file` bash line therefore still
# fails under rovo, but the worker recovers by falling back to its own file
# tools for the same append (confirmed live), which the grant below does cover.
# --config-override itself is single-value (a second occurrence silently
# discards the first, confirmed live), so this is the ONE place that must
# also fold in agent.efficiencyLevel when a supported effort was requested.
# Granted paths are real (symlink-resolved) directories/files under this
# task's home, matching BRIEF_REAL's own resolution: the brief dir (covers
# brief.md/launch-brief.md/report.md), the steering inbox directory (covers
# every steer and its handled/ acknowledgement), and the status file itself.
rovo_config_override_flag() {
  local effort=$1 data_dir=$2 state_dir=$3 id=$4
  local data_real state_real agent_json paths_json config_json
  data_real=$(cd "$data_dir" && pwd -P) || return 1
  state_real=$(cd "$state_dir" && pwd -P) || return 1
  agent_json=
  case "$effort" in
  low | medium | high | max) agent_json="\"agent\":{\"efficiencyLevel\":\"$(json_escape "$effort")\"}," ;;
  esac
  paths_json=$(printf '"%s","%s","%s"' \
    "$(json_escape "$data_real/$id")" \
    "$(json_escape "$state_real/$id.inbox")" \
    "$(json_escape "$state_real/$id.status")")
  config_json="{${agent_json}\"toolPermissions\":{\"allowedExternalPaths\":[$paths_json]}}"
  printf -- '--config-override %s ' "$(shell_quote "$config_json")"
}

# Claude Code path-checks the Read/Glob/Grep file tools (and an Edit's
# mandatory prior Read) against its working directories: the pane cwd plus
# every --add-dir. Since 2.1.257 the first outside read in --permission-mode
# auto parks the pane on a one-time interactive question instead of reading,
# and any "Block" answer on the machine lands
# permissions.blockReadsOutsideWorkingDirectories in user settings, which
# then refuses the same reads under --dangerously-skip-permissions too. A
# Firstmate worker always reads outside its cwd - a secondmate's steers live
# in the PARENT home's state/<id>.inbox, and a ship or scout worker's launch
# record, steers, and brief live in this home's state/operational-inbox,
# state/<id>.inbox, and data/<id>, plus the code root's .agents/skills so the
# worker can read the skill file the launch role names as the fallback for a
# session where the skill name does not resolve - so every Claude launch,
# fresh spawn and relaunch, in both permission modes, grants exactly those
# task-channel directories. The skills grant is that directory, not the
# checkout root, so the grant does not open the whole checkout. Paths resolve
# the way rovo_config_override_flag resolves them
# (real paths under the task's home). The state channel dirs are created
# lazily by their first record, so they are made here: an --add-dir naming a
# directory that does not exist at launch would leave the channel created
# later outside the grant. The grant never covers the whole state/ (watcher
# internals live there) or anything wider.
claude_add_dirs_flag() {  # <kind> <state-dir> <data-dir> <code-root> <task-id>
  local kind=$1 state_dir=$2 data_dir=$3 code_root=$4 id=$5
  local state_real data_real root_real out='' d
  local dirs=()
  state_real=$(cd "$state_dir" && pwd -P) || return 1
  case "$kind" in
  secondmate)
    mkdir -p "$state_real/$id.inbox/handled" || return 1
    dirs=("$state_real/$id.inbox")
    ;;
  *)
    data_real=$(cd "$data_dir" && pwd -P) || return 1
    root_real=$(cd "$code_root" && pwd -P) || return 1
    [ -d "$root_real/.agents/skills" ] || return 1
    mkdir -p "$state_real/operational-inbox" "$state_real/$id.inbox/handled" "$data_real/$id" || return 1
    dirs=("$state_real/operational-inbox" "$state_real/$id.inbox" "$data_real/$id" "$root_real/.agents/skills")
    ;;
  esac
  for d in "${dirs[@]}"; do
    out="$out--add-dir $(shell_quote "$d") "
  done
  printf '%s' "$out"
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || {
    echo "error: firstmate home does not exist or is not a directory: $path" >&2
    return 1
  }
  cd "$path" && pwd -P
}

resolve_project_dir_arg() {
  local path=$1
  case "$path" in
  projects/*) printf '%s/%s\n' "$PROJECTS" "${path#projects/}" ;;
  *) printf '%s\n' "$path" ;;
  esac
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
  "$ancestor"/*) return 0 ;;
  esac
  return 1
}

validate_firstmate_home_for_spawn() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_firstmate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_firstmate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}
