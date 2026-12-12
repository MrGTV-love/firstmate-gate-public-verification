# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-backend-orca.test.sh.

write_spawn_brief() {  # <data-dir> <id>
  local data=$1 id=$2
  fm_test_brief "$data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Orca dispatch.

## Firstmate spec
Verify the Orca lifecycle behavior under test.
EOF
}

make_orca_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_ORCA_LOG:?}"
RESP="${FM_ORCA_RESPONSES:?}"
# One write per call, so two concurrent callers never interleave a log line.
line=orca
for a in "$@"; do line="$line"$'\x1f'"$a"; done
printf '%s\n' "$line" >> "$LOG"
if [ "${1:-}" = status ] && [ "${FM_ORCA_STATUS_RESPONSE:-ready}" != sequence ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
# A keyed case answers by subcommand ("<noun>-<verb>", e.g. repo-show or
# terminal-read) from <key>.exit / <key>.out and keeps no state, so any number of
# callers at once get the same answer and an unscripted subcommand gets the
# default one (empty output, exit 0). Spawn starts a detached home-summary refresh
# part-way through its own calls, and that refresh probes Orca beside them, so a
# spawn case must be keyed. Teardown starts its refresh after its last call.
if [ -f "$RESP/.keyed" ]; then
  key="${1:-}-${2:-}"
  if [ -f "$RESP/$key.exit" ]; then
    exit "$(cat "$RESP/$key.exit")"
  fi
  # A send whose text holds FM_ORCA_FAIL_SEND_TEXT fails, so a case can break one
  # chosen send without caring which call number it is.
  if [ "$key" = terminal-send ] && [ -n "${FM_ORCA_FAIL_SEND_TEXT:-}" ]; then
    case "$*" in *"$FM_ORCA_FAIL_SEND_TEXT"*) exit 1 ;; esac
  fi
  [ -f "$RESP/$key.out" ] && cat "$RESP/$key.out"
  exit 0
fi
# Any other case is driven by one caller, so its responses are numbered by call.
COUNT_FILE="$RESP/.count"
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$COUNT_FILE"
if [ -f "$RESP/$n.exit" ]; then
  exit "$(cat "$RESP/$n.exit")"
fi
[ -f "$RESP/$n.out" ] && cat "$RESP/$n.out"
exit 0
SH
  chmod +x "$fb/orca"
  printf '%s\n' "$fb"
}

orca_case() {  # <name> -> sets CASE_DIR LOG RESP FB
  CASE_DIR="$TMP_ROOT/$1"
  mkdir -p "$CASE_DIR/responses"
  LOG="$CASE_DIR/log"
  RESP="$CASE_DIR/responses"
  : > "$LOG"
  # shellcheck disable=SC2034  # FB is consumed by tests/fm-backend-orca.test.sh.
  FB=$(make_orca_fakebin "$CASE_DIR")
}

# orca_keyed_case <name>: orca_case whose fake answers by subcommand, for a case
# that runs spawn. Script it as "$RESP/<noun>-<verb>.out|.exit".
orca_keyed_case() {  # <name> -> sets CASE_DIR LOG RESP FB
  orca_case "$1"
  : > "$RESP/.keyed"
}

neutral_fm_root() {  # <dir> -> echoes a minimal root with a quiet guard
  local root="$1/root"
  mkdir -p "$root/bin"
  cat > "$root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$root/bin/fm-guard.sh"
  printf '%s\n' "$root"
}

add_tmux_fake() {
  local fb=$1
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_ORCA_LOG:?}"
{
  printf 'tmux'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$LOG"
exit 0
SH
  chmod +x "$fb/tmux"
}
