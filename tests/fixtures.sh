#!/usr/bin/env bash
# tests/fixtures.sh - shared fake-toolchain and spawn-world builders.
#
# Source this from a test file:
#   # shellcheck source=tests/fixtures.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
#
# Generic reporters, temp roots, git fixtures, and fail/pass/fm_test_cleanup
# come from tests/lib.sh, pulled in below. This file owns the shared fake
# no-mistakes, gh, gh-axi, tmux, ssh, and spawn-world helpers. Wake-queue mocks
# stay in wake-helpers.sh; secondmate-lifecycle mocks stay in
# secondmate-helpers.sh.
#
# FM_TEST_NO_MISTAKES_VERSION is the single default version for the shared fake
# no-mistakes banner. Override a single case with FM_FAKE_NO_MISTAKES_VERSION
# rather than editing a stub body.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ -n "${FM_TEST_FIXTURES_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_FIXTURES_SOURCED=1

# Production floors live in bin/fm-tools.tsv. Read defaults from the registry
# so bumping a floor moves shared "supported today" fixtures too.
FM_TEST_NO_MISTAKES_VERSION=$("$ROOT/bin/fm-tool.sh" version no-mistakes)
export FM_TEST_NO_MISTAKES_VERSION
export FM_TEST_NO_MISTAKES_FAKE_VERSION="no-mistakes version v${FM_TEST_NO_MISTAKES_VERSION} (fake)"
export FM_TEST_NO_MISTAKES_FAKE_VERSION_TS="${FM_TEST_NO_MISTAKES_FAKE_VERSION} 2026-06-27T00:02:18Z"
FM_TEST_GH_AXI_VERSION=$("$ROOT/bin/fm-tool.sh" version gh-axi)
export FM_TEST_GH_AXI_VERSION
FM_TEST_OMP_VERSION=$("$ROOT/bin/fm-tool.sh" version omp)
export FM_TEST_OMP_VERSION

# --- fake no-mistakes -------------------------------------------------------

# fm_test_fake_no_mistakes <fakebin>
# Drops a no-mistakes stub that answers --version with
# FM_TEST_NO_MISTAKES_FAKE_VERSION (or FM_FAKE_NO_MISTAKES_VERSION when set)
# and exits 0 for every other invocation.
fm_test_fake_no_mistakes() {
  local fakebin=$1
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\\n' "\${FM_FAKE_NO_MISTAKES_VERSION:-$FM_TEST_NO_MISTAKES_FAKE_VERSION}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
}

# fm_test_fake_no_mistakes_init_doctor <fakebin>
# Secondmate-lifecycle stub: init/doctor touch marker files; other verbs exit 2.
# Does not answer --version (those suites never probe the floor).
fm_test_fake_no_mistakes_init_doctor() {
  local fakebin=$1
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-}" in
  init) touch .no-mistakes-init ;;
  doctor) touch .no-mistakes-doctor ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/no-mistakes"
}

# --- fake gh / gh-axi -------------------------------------------------------

# fm_test_fake_gh <fakebin>
# Authenticates (`gh auth status` exits 0) and otherwise exits 0.
fm_test_fake_gh() {
  local fakebin=$1
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh"
}

# fm_test_fake_gh_axi <fakebin>
# Answers --version with FM_FAKE_GH_AXI_VERSION or FM_TEST_GH_AXI_VERSION.
fm_test_fake_gh_axi() {
  local fakebin=$1
  fm_fake_version_tool "$fakebin" gh-axi FM_FAKE_GH_AXI_VERSION "$FM_TEST_GH_AXI_VERSION"
}

# --- fake tmux / ssh / sleep ------------------------------------------------

# fm_test_fake_tmux_spawn <fakebin>
# Spawn-world tmux: pane_current_path from FM_FAKE_PANE_PATH, session named
# firstmate, window ops succeed, send-keys succeed. When FM_FAKE_LAUNCH_LOG is
# set, each send-keys -l payload is appended one per line. When FM_FAKE_PANE_LOG
# is set, each send-keys TEXT-LINE payload (the pre-launch pane exports, which
# carry no -l) is appended there instead, one per line in send order. Optional
# FM_FAKE_DUPLICATE_WINDOW is printed from list-windows. show-environment
# answers <NAME> from FM_FAKE_TMUX_ENV_<NAME> (session scope, -t) or
# FM_FAKE_TMUX_GLOBAL_ENV_<NAME> (global scope, -g): a value of "-" prints the
# removal marker -NAME, any other value prints NAME=value, and an unset knob
# fails like tmux's "unknown variable".
#
# The pane path defaults to empty when FM_FAKE_PANE_PATH is unset. Window
# cleanup and option operations are no-ops. Launch logging is env-gated, so
# suites that do not set FM_FAKE_LAUNCH_LOG keep a silent send-keys.
fm_test_fake_tmux_spawn() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    if [ -n "${FM_FAKE_DUPLICATE_WINDOW:-}" ]; then
      printf '%s\n' "$FM_FAKE_DUPLICATE_WINDOW"
    fi
    exit 0
    ;;
  has-session|new-session|new-window|kill-window|set-window-option) exit 0 ;;
  capture-pane)
    # A suite that asserts on what a spawn does with the pane's screen opts in
    # with FM_FAKE_CAPTURE_FILE (the screen to show) and may add
    # FM_FAKE_CAPTURE_HOOK (a command run on every capture, standing in for
    # whatever changes the screen or the harness's records over time).
    [ -z "${FM_FAKE_CAPTURE_HOOK:-}" ] || eval "$FM_FAKE_CAPTURE_HOOK" >/dev/null 2>&1
    case " $* " in
      *" -S -0 "*) ;;
      *) [ -z "${FM_FAKE_CAPTURE_HISTORY_FILE:-}" ] || [ ! -f "$FM_FAKE_CAPTURE_HISTORY_FILE" ] || cat "$FM_FAKE_CAPTURE_HISTORY_FILE" ;;
    esac
    [ -z "${FM_FAKE_CAPTURE_FILE:-}" ] || [ ! -f "$FM_FAKE_CAPTURE_FILE" ] || cat "$FM_FAKE_CAPTURE_FILE"
    exit 0
    ;;
  show-environment)
    knob=FM_FAKE_TMUX_ENV_
    for a in "$@"; do
      [ "$a" = -g ] && knob=FM_FAKE_TMUX_GLOBAL_ENV_
    done
    name=${!#}
    knob=$knob$name
    if [ -z "${!knob+x}" ]; then
      printf 'unknown variable: %s\n' "$name" >&2
      exit 1
    fi
    if [ "${!knob}" = - ]; then
      printf -- '-%s\n' "$name"
    else
      printf '%s=%s\n' "$name" "${!knob}"
    fi
    exit 0
    ;;
  send-keys)
    # The actual pre-admission provisioning command needs a shell result, even
    # in fixture transport. Only its private staged script is executed here;
    # harness launches retain the existing non-executing recorder below.
    for a in "$@"; do
      case "$a" in
        "bash -- '"*"/.slot-provision."*"'")
          staged=${a#"bash -- '"}
          staged=${staged%"'"}
          bash -- "$staged" </dev/null || exit 1
          ;;
      esac
    done
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          # A spawn types a short line sourcing its staged launch file; log
          # the staged command itself so suites assert what the pane runs.
          # Direct literals past the terminal line buffer are truncated, so a
          # long launch only survives when it arrived through that short source.
          case "$a" in
            ". '"*"'")
              staged=${a#". '"}
              staged=${staged%"'"}
              if [ -f "$staged" ]; then
                a=$(cat "$staged")
              elif [ "${#a}" -gt 1024 ]; then
                a=${a:0:1024}
              fi
              ;;
            *)
              if [ "${#a}" -gt 1024 ]; then
                a=${a:0:1024}
              fi
              ;;
          esac
          printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
        fi
        prev=$a
      done
    fi
    # The pre-launch pane exports ride the text-line form
    # (`send-keys -t <target> <text> Enter`), which carries no -l flag, so a
    # suite that asserts on what the pane shell received opts in with its own
    # log. Skip the flags, the target, and the trailing key so only the payload
    # is recorded, one per line, in send order.
    if [ -n "${FM_FAKE_PANE_LOG:-}" ]; then
      shift
      skip_next=
      literal=
      for a in "$@"; do
        if [ -n "$skip_next" ]; then skip_next=; continue; fi
        case "$a" in
          -t) skip_next=1; continue ;;
          -l) literal=1; continue ;;
          Enter|C-m) continue ;;
          *) [ -n "$literal" ] || printf '%s\n' "$a" >> "$FM_FAKE_PANE_LOG" ;;
        esac
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# fm_test_fake_tmux_send <fakebin>
# Send-world tmux: logs send-keys -l payloads to FM_SEND_LOG, reports a numeric
# cursor_y, and renders an empty bordered composer so the submit path reads
# empty. Env knobs:
#   FM_FAKE_TMUX_SEND_FAIL=1  send-keys exits 1
#   FM_FAKE_TMUX_COMPOSER=pending  capture-pane shows leftover composer text
fm_test_fake_tmux_send() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ] && exit 1
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
    fi
    exit 0
    ;;
  display-message)
    for a in "$@"; do
      case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac
    done
    printf 'fakepane\n'
    exit 0
    ;;
  capture-pane)
    if [ "${FM_FAKE_TMUX_COMPOSER:-}" = pending ]; then
      printf '╭──────────────╮\n│ leftover txt │\n╰──────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0
    ;;
  list-windows) printf 'win\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# fm_test_fake_ssh <fakebin> [name]
# Records argv to FM_SSH_LOG, consumes stdin, exits FM_FAKE_SSH_RC (default 0).
# Default name is fake-ssh so tests can point FM_SSH_BIN at it without
# shadowing a real ssh on PATH.
fm_test_fake_ssh() {
  local fakebin=$1 name=${2:-fake-ssh}
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' "$*" >> "${FM_SSH_LOG:-/dev/null}"
exit "${FM_FAKE_SSH_RC:-0}"
SH
  chmod +x "$fakebin/$name"
}

# fm_test_fake_sleep_noop <fakebin>
fm_test_fake_sleep_noop() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# fm_test_fake_sleep_log <fakebin>
# Records each requested duration to FM_SLEEP_LOG instead of sleeping.
fm_test_fake_sleep_log() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "${FM_SLEEP_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# --- spawn-world ------------------------------------------------------------

# fm_test_spawn_home <home> [harness]
# Minimal firstmate home layout plus watcher-liveness beat. Optional harness
# pin is written to config/crew-harness.
fm_test_spawn_home() {
  local home=$1 harness=${2-}
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  touch "$home/state/.last-watcher-beat"
  if [ -n "$harness" ]; then
    printf '%s\n' "$harness" > "$home/config/crew-harness"
  fi
}

# fm_test_record_dispatch <home> <id> <status> [<harness> <model> <effort>]
# Writes the task record bin/fm-dispatch-resolve.sh leaves in data/<id>/ (its
# documented shape: task, status, and profile with null for an unset axis),
# which fm-spawn.sh requires while config/crew-dispatch.json is active.
fm_test_record_dispatch() {
  local home=$1 id=$2 status=$3
  mkdir -p "$home/data/$id"
  jq -cn --arg id "$id" --arg status "$status" --arg h "${4:-}" --arg m "${5:-}" --arg e "${6:-}" '
    def opt: if . == "" then null else . end;
    {task: $id, status: $status,
     profile: (if $status == "clear" then {harness: $h, model: ($m | opt), effort: ($e | opt)} else null end)}' \
    > "$home/data/$id/dispatch-resolution.json"
}

# fm_test_record_dispatch_off <home>: record an off resolution for every brief
# under <home>/data that has no record yet, so a spawn under an active
# crew-dispatch.json takes the manual intake's explicit flags exactly as an
# unconfigured resolver allows. fm_test_run_spawn calls it unless
# FM_TEST_DISPATCH_RECORD_AUTO=0, which a test of the missing-record refusal sets.
fm_test_record_dispatch_off() {
  local home=$1 brief id
  for brief in "$home"/data/*/brief.md; do
    [ -f "$brief" ] || continue
    id=${brief%/brief.md}
    id=${id##*/}
    [ -e "$home/data/$id/dispatch-resolution.json" ] || fm_test_record_dispatch "$home" "$id" off
  done
}

# fm_test_spawn_brief <home> <id> [captain-intent]
# A ship or scout brief with an adopted task contract (fm_test_contract) and a
# PR size budget, so a fresh spawn gets past every brief check.
fm_test_spawn_brief() {
  local home=$1 id=$2 intent=${3:-brief for $2}
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
$intent

## Firstmate spec
Exercise the spawn behavior under test.
EOF
  fm_test_contract_brief "$home/data/$id/brief.md"
}

# fm_test_spawn_contract_case <root> <kind> <id> [<brief-line>...]
# Spawn a no-mistakes ship or a scout from fm_test_spawn_brief, after appending
# each <brief-line> to its task Definition Of Done section and running the
# optional FM_TEST_CONTRACT_EDIT command with the contract path as its argument.
# Prints the spawn output and returns its status; the home is <root>/<kind>/home.
fm_test_spawn_contract_case() {
  local root=$1 kind=$2 id=$3 home project wt fakebin line
  local -a args
  shift 3
  home="$root/$kind/home"
  project="$root/$kind/project"
  wt="$root/$kind/wt"
  fm_test_spawn_home "$home" claude >/dev/null
  fakebin=$(make_spawn_fakebin "$root/$kind/fake" claude)
  fm_git_worktree "$project" "$wt" "wt-$kind" >/dev/null
  fm_test_spawn_brief "$home" "$id" 'Export every fixture ticket.'
  for line in "$@"; do printf '%s\n' "$line" >> "$home/data/$id/brief.md"; done
  [ -z "${FM_TEST_CONTRACT_EDIT:-}" ] || "$FM_TEST_CONTRACT_EDIT" "$home/data/$id/contract.md"
  if [ "$kind" = ship ]; then args=(--mode no-mistakes --yolo off); else args=(--scout); fi
  FM_BACKEND=tmux fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$project" "${args[@]}" 2>&1
}

# fm_test_make_spawn_fakebin <dir> [extra-exit0-tool...]
# Creates <dir>/fakebin with the spawn tmux stub, a no-op treehouse, and any
# extra exit-0 tools. Echoes the fakebin path.
fm_test_make_spawn_fakebin() {
  local dir=$1 fakebin
  shift
  fakebin=$(fm_fakebin "$dir")
  fm_test_fake_tmux_spawn "$fakebin"
  fm_fake_exit0 "$fakebin" treehouse "$@"
  if [ -x "$fakebin/omp" ]; then
    fm_fake_version_tool "$fakebin" omp FM_FAKE_OMP_VERSION "$FM_TEST_OMP_VERSION"
  fi
  printf '%s\n' "$fakebin"
}

# Drop-in name used by the spawn suites. Extra args are additional exit-0 tools
# (gh, gh-axi, pi, ...).
make_spawn_fakebin() {
  fm_test_make_spawn_fakebin "$@"
}

# fm_test_run_spawn <home> <pane-path> <fakebin> [fm-spawn args...]
# Common spawn env. Extra variables in the caller (GROK_HOME, FM_FAKE_LAUNCH_LOG,
# CLAUDE_CONFIG_DIR, ...) are inherited. The Git hook verdict wait follows
# tests/lib.sh's default (none) unless the caller sets it. Does not add --mode/--yolo; ship tests
# that need a delivery contract pass those flags themselves.
# fm_test_spawn_script: the fm-spawn.sh a test runs. With FM_TEST_STUB_SUMMARY_REFRESH=1 it is the same code in a
# private copy of this checkout whose detached home-summary refresh does nothing: the real refresh reaches
# fm_run_timed, which signals processes, and this host's rules keep tests from doing that. The copy keeps its git
# history (spawn's own history gate reads it) and is named by the checkout's HEAD, diff and untracked files (name and
# content), so it is built once per distinct state of the code under test.
fm_test_spawn_script() {
  local root_real root_key key prefix tree stage old
  if [ "${FM_TEST_STUB_SUMMARY_REFRESH:-0}" != 1 ]; then
    printf '%s\n' "$ROOT/bin/fm-spawn.sh"
    return
  fi
  root_real=$(cd "$ROOT" && pwd -P) || return 1
  root_key=$(printf '%s\n' "$root_real" | shasum -a 256 | cut -c1-12) || return 1
  key=$(
    set -o pipefail
    { git -C "$ROOT" rev-parse HEAD; git -C "$ROOT" diff HEAD; git -C "$ROOT" ls-files -o --exclude-standard -z | sort -z |
      while IFS= read -r -d '' untracked; do
        hash=$(git -C "$ROOT" hash-object -- "$untracked") || exit 1
        printf '%s %s\n' "$hash" "$untracked"
      done; } 2>/dev/null | shasum -a 256 | cut -c1-16
  ) || return 1
  prefix="${TMPDIR:-/tmp}/fm-spawn-tree-$(id -u)-$root_key-"
  tree="${prefix}$key"
  if [ ! -x "$tree/bin/fm-spawn.sh" ]; then
    stage="$tree.part.$$"
    rm -rf "$stage"
    if ! git clone -q --shared "$ROOT" "$stage" >/dev/null 2>&1; then
      rm -rf "$stage"
      git clone -q --no-hardlinks "$ROOT" "$stage" >/dev/null 2>&1 || return 1
    fi
    (cd "$ROOT" && tar --exclude=./.git --exclude=./graft --exclude=./node_modules --exclude=./tests --exclude=./.worktrees --exclude=./.repair-worktrees --exclude=./.scratch --exclude=./.cache-npm --exclude=./.lavish --exclude=./_research --exclude='*.pkg' -cf - .) | (cd "$stage" && tar -xf -) || { rm -rf "$stage"; return 1; }
    printf '#!/bin/sh\nexit 0\n' > "$stage/bin/fm-home-summary-refresh.sh"
    chmod +x "$stage/bin/fm-home-summary-refresh.sh"
    if ! mv "$stage" "$tree" 2>/dev/null; then
      rm -rf "$stage"
    fi
    # Prune earlier state keys for this same checkout so repeated edits do not
    # accumulate hundreds of MB per edit in TMPDIR.
    for old in "${prefix}"*; do
      [ -d "$old" ] || continue
      case "$old" in
        "$tree"|*.part.*) continue ;;
      esac
      rm -rf "$old" 2>/dev/null || true
    done
  fi
  printf '%s\n' "$tree/bin/fm-spawn.sh"
}

# fm_test_late_dirt_shim <fakebin> <copy> <file> <content>: a git wrapper that writes <content> to <file> the
# first time the governed preparation reads the status of <copy> (bin/fm-slot-provision-lib.sh fm_slot_check_copy: the
# one status read without -z), which is AFTER the proof has read the copy's status. It models work that appears between
# the two, the only way left to make a governed preparation refuse for dirt, since a copy that is dirty at the proof is
# skipped.
fm_test_late_dirt_shim() {
  local real_git
  real_git=$(command -v git)
  cat > "$1/git" <<SH
#!/usr/bin/env bash
case "\$*" in *'-C $2 '*'status --porcelain=v1 --untracked-files=all --ignore-submodules=none'|*'-C $2 status --porcelain=v1 --untracked-files=all --ignore-submodules=none')
  if [ ! -e '$1/late-dirt.done' ]; then : > '$1/late-dirt.done'; printf '%s\\n' '$4' > '$3'; fi ;;
esac
exec '$real_git' "\$@"
SH
  chmod +x "$1/git"
}

fm_test_run_spawn() {
  local home=$1 pane=$2 fakebin=$3 spawn_script
  shift 3
  spawn_script=$(fm_test_spawn_script) || { echo "error: the stubbed spawn tree could not be built; no spawn was run" >&2; return 1; }
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so every spawn here runs against a throwaway
  # HOME; without it the suite would write the developer's real ~/.claude.json.
  # CLAUDE_CONFIG_DIR must be pinned too, and pinned EMPTY: the script resolves
  # the store as ${CLAUDE_CONFIG_DIR:-${HOME:-}}, so a value inherited from the
  # developer's shell would beat the throwaway HOME and the sandbox would not
  # hold, while an empty value falls through to it. Empty rather than a path
  # because bin/fm-spawn.sh prefixes the launch only when the value is non-empty,
  # so every launch-shape assertion in the suite keeps reading the same command.
  # A test that needs the set case opts in through FM_TEST_CLAUDE_CONFIG_DIR.
  local spawn_home=$home/user-home
  mkdir -p "$spawn_home"
  if [ "${FM_TEST_DISPATCH_RECORD_AUTO:-1}" != 0 ] && [ -f "$home/config/crew-dispatch.json" ]; then
    fm_test_record_dispatch_off "$home"
  fi
  FM_ROOT_OVERRIDE='' FM_HOME="$home" HOME="$spawn_home" \
    CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$pane" TMUX="${TMUX:-fake,1,0}" \
    FM_CLAUDE_START_POLL_INTERVAL="${FM_CLAUDE_START_POLL_INTERVAL:-0.02}" \
    FM_GIT_HOOKS_VERDICT_POLLS="${FM_GIT_HOOKS_VERDICT_POLLS:-0}" \
    PATH="$fakebin:$PATH" \
    "$spawn_script" "$@" 2>&1
}

# --- TeamClaude launcher stubs ----------------------------------------------

# The proxy URL and CA path the fake `teamclaude env` exports, so assertions
# name exactly what only that command could have put in a worker's environment.
FM_TEST_TEAMCLAUDE_PROXY=http://127.0.0.1:13456
FM_TEST_TEAMCLAUDE_CA=/fm-test/teamclaude-ca.pem

# fm_test_fake_teamclaude <fakebin>
# Stubs the TeamClaude CLI and a recording claude for config/claude-launcher
# cases. `teamclaude status` exits FM_FAKE_TEAMCLAUDE_STATUS (default 0);
# `teamclaude env` prints the forward-proxy export lines the real command prints.
# teamclaude appends its environment to FM_FAKE_TEAMCLAUDE_ENV_LOG, and claude
# to FM_FAKE_CLAUDE_ENV_LOG (and its arguments to <that>.args), when those are
# set directly or through fm_fake_config.
fm_test_fake_teamclaude() {
  local fakebin=$1
  cat > "$fakebin/teamclaude" <<SH
#!/usr/bin/env bash
[ ! -f "\${0%/*}/.fm-fake-config" ] || . "\${0%/*}/.fm-fake-config"
[ -z "\${FM_FAKE_TEAMCLAUDE_ENV_LOG:-}" ] || env >> "\$FM_FAKE_TEAMCLAUDE_ENV_LOG"
case "\${1:-}" in
  status) exit "\${FM_FAKE_TEAMCLAUDE_STATUS:-0}" ;;
  env)
    for name in HTTPS_PROXY HTTP_PROXY https_proxy http_proxy; do
      printf 'export %s=%s\n' "\$name" '$FM_TEST_TEAMCLAUDE_PROXY'
    done
    printf '%s\n' "export NODE_EXTRA_CA_CERTS='$FM_TEST_TEAMCLAUDE_CA'" 'unset ANTHROPIC_BASE_URL'
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ ! -f "${0%/*}/.fm-fake-config" ] || . "${0%/*}/.fm-fake-config"
[ -z "${FM_FAKE_CLAUDE_ENV_LOG:-}" ] || {
  env >> "$FM_FAKE_CLAUDE_ENV_LOG"
  printf '%s\n' "$@" >> "$FM_FAKE_CLAUDE_ENV_LOG.args"
}
exit 0
SH
  chmod +x "$fakebin/teamclaude" "$fakebin/claude"
}

# fm_test_claude_session_args <args-file> <task-meta>
# Prints the arguments a fake claude recorded, one per line, without the
# session id a confined launch carries. A launch whose metadata records
# write_confinement=seatbelt-v1 must pass exactly one `--session-id <uuid>`,
# and that uuid must be the claude_session_id the metadata records; an
# unconfined launch must pass none. Prints nothing and fails otherwise.
fm_test_claude_session_args() {
  local args_file=$1 meta=$2 session
  if grep -qx 'write_confinement=seatbelt-v1' "$meta"; then
    session=$(grep '^claude_session_id=' "$meta" | tail -1 | cut -d= -f2-)
    [ -n "$session" ] || return 1
    awk -v session="$session" '
      $0 == "--session-id" { if (seen++ || getline id <= 0 || id != session) bad = 1; next }
      { kept[++n] = $0 }
      END { if (bad || !seen) exit 1; for (i = 1; i <= n; i++) print kept[i] }
    ' "$args_file"
  else
    ! grep -qx -- --session-id "$args_file" || return 1
    cat "$args_file"
  fi
}

# fm_test_teamclaude_launch_env <fakebin> <launch-command> <env-out>
# Runs one recorded launch command as a pane would, but in a clean
# non-interactive /bin/sh: no inherited proxy environment and no shell aliases,
# so any proxy setting the recording claude reports came from the launch itself.
# The fake teamclaude's own environment lands in <env-out>.teamclaude.
fm_test_teamclaude_launch_env() {
  local fakebin=$1 launch=$2 out=$3 bash_dir
  bash_dir=$(fm_test_bash_only_dir "$(dirname "$out")")
  : > "$out"
  : > "$out.teamclaude"
  fm_fake_config "$fakebin" FM_FAKE_CLAUDE_ENV_LOG="$out" FM_FAKE_TEAMCLAUDE_ENV_LOG="$out.teamclaude"
  env -i HOME="$(dirname "$fakebin")" PATH="$fakebin:$bash_dir:/usr/bin:/bin" \
    /bin/sh -c "$launch" </dev/null >/dev/null 2>&1
}

# fm_test_assert_teamclaude_launch <fakebin> <launch-command> <label> [<env-out>]
# Asserts the launch starts Firstmate's TeamClaude launcher and that running it
# hands claude the proxy and CA variables `teamclaude env` exported.
fm_test_assert_teamclaude_launch() {
  local fakebin=$1 launch=$2 label=$3 out
  out="${4:-$(dirname "$fakebin")/claude-env.$RANDOM}"
  fm_test_teamclaude_launch_env "$fakebin" "$launch" "$out" \
    || fail "$label: the recorded launch command failed: $launch"
  grep -Fqx "HTTPS_PROXY=$FM_TEST_TEAMCLAUDE_PROXY" "$out" \
    || fail "$label: claude did not receive HTTPS_PROXY from teamclaude: $(cat "$out")"
  grep -Fqx "NODE_EXTRA_CA_CERTS=$FM_TEST_TEAMCLAUDE_CA" "$out" \
    || fail "$label: claude did not receive the TeamClaude CA from teamclaude: $(cat "$out")"
}

# --- send-world stubs -------------------------------------------------------

# make_stubs <dir>
# Send-world fakebin: send tmux + no-op sleep. Echoes the fakebin path.
# Suites that need recording sleep, herdr, or ssh add those on top of this
# fakebin (or replace sleep via fm_test_fake_sleep_log).
make_stubs() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_test_fake_tmux_send "$fakebin"
  fm_test_fake_sleep_noop "$fakebin"
  printf '%s\n' "$fakebin"
}

# --- stateful fake treehouse pool -------------------------------------------

# fm_test_pool_treehouse <fakebin> <state-file> <log>
# A treehouse stub whose pool is the JSON array in <state-file>, one row per copy in the shape `treehouse status --json`
# prints: name, path, status (leased or available), lease_holder (empty when unleased), lease_id, processes. Every call is
# logged as one line of its arguments. `status --json` prints the file; `lease --path P --lease-holder H` marks the row
# leased to H (FM_TEST_LEASE_AS records another holder instead, FM_TEST_LEASE_RC makes it fail); `return P
# [--if-lease-holder H]` frees the row, and exits 1 without changing it when H is not the row's current holder, as the real
# conditional return does (FM_TEST_RETURN_RC makes it fail; FM_TEST_BEFORE_RETURN and FM_TEST_AFTER_RETURN name a command it
# evaluates before it changes the row and after it has, so a test can stop the caller in either window); `pool-dir` names an
# empty folder. The stub never resets a
# copy and never deletes one, so a test reads the pool state and the copy itself afterwards.
fm_test_pool_treehouse() {
  local fakebin=$1 state=$2 log=$3
  mkdir -p "$fakebin" "$(dirname "$state")"
  [ -e "$state" ] || printf '[]\n' > "$state"
  : > "$log"
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
state='$state'
log='$log'
printf '%s\n' "\$*" >> "\$log"
update() { local tmp; tmp=\$(mktemp "\$state.XXXXXX") && jq "\$@" "\$state" > "\$tmp" && mv "\$tmp" "\$state"; }
case "\${1:-}" in
  status) cat "\$state" ;;
  pool-dir) mkdir -p "\$state.pool" && printf '%s\n' "\$state.pool" ;;
  get)
    shift
    holder=''
    for a in "\$@"; do
      case "\$a" in
        --help|-h)
          printf 'Usage:\n  treehouse get [flags]\nFlags:\n  --lease\n  --lease-holder string\n'
          exit 0
          ;;
      esac
    done
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        --lease-holder) holder=\${2:-}; shift ;;
        --lease-holder=*) holder=\${1#--lease-holder=} ;;
      esac
      shift
    done
    n=0
    [ -f "\$state.get-count" ] && n=\$(cat "\$state.get-count")
    n=\$((n + 1))
    printf '%s\n' "\$n" > "\$state.get-count"
    [ -z "\${FM_TEST_AT_GET:-}" ] || eval "\$FM_TEST_AT_GET"
    next=\$(jq -r '[.[] | select(.status == "available")][0].path // ""' "\$state")
    if [ -z "\$next" ]; then
      echo "no available worktree in fake pool" >&2
      exit 1
    fi
    update --arg p "\$next" --arg h "\$holder" \
      'map(if .path == \$p then .status = "leased" | .lease_holder = \$h | .lease_id = "lease-1" else . end)' || exit 1
    [ -z "\${FM_TEST_PANEPATH_FILE:-}" ] || printf '%s\n' "\$next" > "\$FM_TEST_PANEPATH_FILE"
    printf '%s\n' "\$next"
    ;;
  lease)
    shift
    path='' holder=''
    while [ "\$#" -gt 0 ]; do
      case "\$1" in --path) path=\$2; shift ;; --lease-holder) holder=\$2; shift ;; esac
      shift
    done
    [ "\${FM_TEST_LEASE_RC:-0}" = 0 ] || exit "\$FM_TEST_LEASE_RC"
    update --arg p "\$path" --arg h "\${FM_TEST_LEASE_AS:-\$holder}" \
      'map(if .path == \$p then .status = "leased" | .lease_holder = \$h | .lease_id = "lease-1" else . end)' || exit 1
    printf '%s\n' "\$path"
    ;;
  return)
    shift
    path='' holder='' conditional=0 want_lease_id='' want_head='' want_reset_ref=''
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        --if-lease-holder) holder=\$2; conditional=1; shift ;;
        --if-lease-id) want_lease_id=\$2; shift ;;
        --if-head) want_head=\$2; shift ;;
        --if-reset-ref) want_reset_ref=\$2; shift ;;
        -*) ;;
        *) path=\$1 ;;
      esac
      shift
    done
    [ "\${FM_TEST_RETURN_RC:-0}" = 0 ] || exit "\$FM_TEST_RETURN_RC"
    [ -z "\${FM_TEST_BEFORE_RETURN:-}" ] || eval "\$FM_TEST_BEFORE_RETURN"
    [ "\$(jq --arg p "\$path" 'any(.[]; .path == \$p)' "\$state")" = true ] || { echo "no worktree at \$path" >&2; exit 1; }
    current=\$(jq -r --arg p "\$path" '[.[] | select(.path == \$p)][0].lease_holder // ""' "\$state")
    if [ "\$conditional" = 1 ] && [ "\$current" != "\$holder" ]; then
      echo "the lease holder is '\$current', not '\$holder'" >&2
      exit 1
    fi
    if [ -n "\$want_lease_id" ]; then
      current_id=\$(jq -r --arg p "\$path" '[.[] | select(.path == \$p)][0].lease_id // ""' "\$state")
      if [ "\$current_id" != "\$want_lease_id" ]; then
        echo "the lease id is '\$current_id', not '\$want_lease_id'" >&2
        exit 1
      fi
    fi
    if [ -n "\$want_head" ]; then
      actual_head=\$(git -C "\$path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
      if [ "\$actual_head" != "\$want_head" ]; then
        echo "the HEAD is '\$actual_head', not '\$want_head'" >&2
        exit 1
      fi
    fi
    if [ -n "\$want_reset_ref" ]; then
      if ! git -C "\$path" rev-parse --verify --quiet "\$want_reset_ref^{commit}" >/dev/null 2>&1; then
        echo "the reset ref '\$want_reset_ref' does not exist" >&2
        exit 1
      fi
    fi
    update --arg p "\$path" 'map(if .path == \$p then .status = "available" | .lease_holder = "" | .lease_id = "" else . end)' || exit 1
    echo "Worktree returned to pool." >&2
    [ -z "\${FM_TEST_AFTER_RETURN:-}" ] || eval "\$FM_TEST_AFTER_RETURN"
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse"
}

# fm_test_pool_row <state-file> <copy-path> [<holder>] [<processes-json>]
# Adds <copy-path> (resolved to its real path, the form treehouse prints) to the fake pool: leased to <holder> when one is
# given, else available.
fm_test_pool_row() {
  local state=$1 path holder=${3:-} procs=${4:-[]} tmp name
  path=$(cd "$2" && pwd -P) || return 1
  name=$(jq 'length + 1' "$state")
  tmp=$(mktemp "$state.XXXXXX") || return 1
  jq --arg n "$name" --arg p "$path" --arg h "$holder" --argjson procs "$procs" \
    '. + [{name: $n, path: $p, status: (if $h == "" then "available" else "leased" end), branch: "", detached: true, flavor: "git",
      lease_id: (if $h == "" then "" else "lease-0" end), lease_holder: $h, processes: $procs}]' "$state" > "$tmp" && mv "$tmp" "$state"
}

# fm_test_pool_holder <state-file> <copy-path>: the copy's lease holder in the fake pool ("" when it is not leased).
fm_test_pool_holder() {
  jq -r --arg p "$(cd "$2" && pwd -P)" '[.[] | select(.path == $p)][0].lease_holder // ""' "$1"
}
