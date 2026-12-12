#!/usr/bin/env bash
# Shared fixtures for the inactive terminal-outcome reconciliation suites
# (tests/fm-inactive-reconcile.test.sh and tests/fm-inactive-reconcile-live.test.sh):
# fake crew-state, tmux and no-mistakes tools, home and child builders, and the
# reconcile, report and receipt readers they assert through.
# The suites that source this file read globals it assigns, so they read as
# "unused" here.
# shellcheck disable=SC2034
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECON="$ROOT/bin/fm-inactive-reconcile.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-inactive-reconcile)
fm_git_identity fmtest fmtest@example.invalid

set_mtime() { # <epoch> <path>
  local epoch=$1 path=$2 stamp
  if stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$path"
  else
    stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$path"
  fi
}

age() { # <path>...
  local path now
  now=$(( $(date +%s) - 120 ))
  for path in "$@"; do set_mtime "$now" "$path"; done
}

make_tools() { # <world>
  local world=$1 fake
  fake="$world/fakebin"
  mkdir -p "$fake"
  # Mirrors bin/fm-crew-state.sh's one canonical line, including the source and
  # detail fields a terminal outcome must take its PR identity from.
  cat > "$fake/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: %s · source: %s%s\n' "${FM_FAKE_CREW_STATE:-unknown}" \
  "${FM_FAKE_CREW_SOURCE:-fake}" "${FM_FAKE_CREW_DETAIL:+ · $FM_FAKE_CREW_DETAIL}"
SH
  cat > "$fake/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) [ -z "${FM_FAKE_PANE_CMD:-}" ] || printf 'fm-%s\n' "${FM_FAKE_TASK_ID:?}" ;;
  display-message)
    case "$*" in
      *pane_tty*) ;;
      *pane_current_command*) printf '%s\n' "${FM_FAKE_PANE_CMD:-zsh}" ;;
      *) printf '%%1\n' ;;
    esac
    ;;
  capture-pane) printf 'idle\n> \n' ;;
esac
SH
  cat > "$fake/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "axi status" ] || exit 2
if [ -n "${FM_FAKE_NM_HANG:-}" ]; then
  printf '%s\n' "$PWD" >> "$FM_FAKE_NM_HANG"
  exec sleep 60
fi
if [ -n "${FM_FAKE_NM_BURN_SECS:-}" ]; then
  end=$((SECONDS + FM_FAKE_NM_BURN_SECS))
  while [ "$SECONDS" -lt "$end" ]; do :; done  # fixed-wait: pacing - the fake daemon burns CPU for the requested seconds
fi
head=$(git rev-parse HEAD 2>/dev/null) || exit 1
printf 'run:\n  id: "INACTIVE"\n  branch: fixture\n  status: completed\n  head_sha: %s\noutcome: passed\n' "$head"
SH
  local tool
  for tool in gh gh-axi curl; do
    cat > "$fake/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "${FM_FORGE_LOG:?}"
exit 97
SH
  done
  chmod +x "$fake"/*
}

make_world() { # <name>
  WORLD="$TMP_ROOT/$1"
  MAIN="$WORLD/main"
  MATE="$WORLD/mate"
  mkdir -p "$WORLD/root" "$MAIN"/{state,data,config,projects} "$MATE"/{state,data,config,projects,bin}
  : > "$MATE/AGENTS.md"
  make_tools "$WORLD"
  : > "$WORLD/forge.log"
}

bind_secondmate() { # <local|remote>
  local route=$1
  printf 'mate\n' > "$MATE/.fm-secondmate-home"
  if [ "$route" = local ]; then
    cat > "$MATE/.fm-secondmate-parent" <<EOF
schema=fm-secondmate-parent.v1
route=local
parent_home=$MAIN
EOF
  else
    cat > "$MATE/.fm-secondmate-parent" <<'EOF'
schema=fm-secondmate-parent.v1
route=remote
EOF
  fi
}

# CHILD_PR overrides the recorded PR. The acceptance gate reads no-mistakes for
# a Gerrit no-mistakes ship (its custody check), so the stalled-read tests use a
# Gerrit change; a recorded GitHub PR is accepted without a daemon read.
write_child() { # <home> <id> <status> [spawn-gen]
  local home=$1 id=$2 status=$3 spawn_gen=${4:-s${BASHPID:-$$}.$RANDOM} sha
  mkdir -p "$home/projects/$id"
  git -C "$home/projects/$id" init -q
  git -C "$home/projects/$id" commit -q --allow-empty -m init
  sha=$(git -C "$home/projects/$id" rev-parse HEAD)
  git -C "$home/projects/$id" update-ref refs/remotes/origin/main "$sha"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$home/projects/$id" "project=$home/projects/$id" \
    'harness=codex' 'kind=ship' 'mode=no-mistakes' 'yolo=off' \
    "spawn_gen=$spawn_gen" "pr=${CHILD_PR:-https://example.test/owner/repo/pull/1}" \
    "pr_head=$sha"
  printf '%s\n' "$status" > "$home/state/$id.status"
  : > "$home/state/$id.turn-ended"
  age "$home/state/$id.meta" "$home/state/$id.status" "$home/state/$id.turn-ended"
}

write_mate_meta() {
  fm_write_secondmate_meta "$MAIN/state/mate.meta" "$MATE"
  printf 'working: delegated scope\n' > "$MAIN/state/mate.status"
  age "$MAIN/state/mate.meta" "$MAIN/state/mate.status"
}

run_reconcile() { # <home> [--startup]
  local home=$1 option=${2:-}
  PATH="$WORLD/fakebin:$PATH" FM_ROOT_OVERRIDE="$WORLD/root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_INACTIVE_RECONCILE_SECS=60 FM_INACTIVE_CREW_STATE_BIN="$WORLD/fakebin/fm-crew-state.sh" \
    FM_FORGE_LOG="$WORLD/forge.log" "$RECON" scan ${option:+"$option"}
}

# The teardown-side entry point: deliver one child's terminal ledger line for a
# caller holding its meta lock.
run_report() { # <home> <child> [--force]
  local home=$1 child=$2 option=${3:-}
  PATH="$WORLD/fakebin:$PATH" FM_ROOT_OVERRIDE="$WORLD/root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_INACTIVE_CREW_STATE_BIN="$WORLD/fakebin/fm-crew-state.sh" \
    FM_FORGE_LOG="$WORLD/forge.log" "$RECON" report "$child" ${option:+"$option"}
}

wake_count() { # <home> <key prefix>
  grep -c "$2" "$1/state/.wake-queue" 2>/dev/null || true
}

outcome_count() { # <home> <suffix>
  find "$1/state/terminal-outcomes" -type f -name "*.$2" 2>/dev/null | wc -l | tr -d ' '
}

reported_outcome_key() { # <home> <id> <state>
  local home=$1 id=$2 state=$3 record key
  for record in "$home/state/terminal-outcomes"/*.reported; do
    [ -f "$record" ] || continue
    grep -Fxq "task_id=$id" "$record" || continue
    grep -Fxq "state=$state" "$record" || continue
    key=$(sed -n 's/^outcome_key=//p' "$record")
    case "$key" in
      "child-outcome-$id-$state-"[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) printf '%s\n' "$key"; return 0 ;;
    esac
  done
  return 1
}

prime_seen() { # <state> <status|turn-ended>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    case "$3" in
      *.status) fm_wake_status_mark_current "$2" "$3" ;;
      *) fm_wake_signal_sig_to sig "$3" && printf "%s" "$sig" > "$(fm_wake_signal_seen_path "$2" "$3")" ;;
    esac
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$1" "$2"
}

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# A live holder of <lock-path> in <home> until <release-file> appears (or 120 s
# pass), announced by <ready-file>; the caller reaps it.
hold_lock() { # <home> <lock-path> <ready-file> <release-file>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$2"
    : > "$3"
    i=0
    while [ ! -e "$4" ] && [ "$i" -lt 2400 ]; do sleep 0.05; i=$((i + 1)); done
    fm_lock_release "$2"
  ' _ "$ROOT" "$2" "$3" "$4" &
}

wait_for_file() { # <path>
  fm_test_wait_until --progress-file "$1" -- test -e "$1"
}

meta_lock_of() { # <home> <id>
  FM_STATE_OVERRIDE="$1/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_meta_lock_path "$2"' \
    _ "$ROOT" "$1/state/$2.meta"
}

wake_lock_of() { # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" bash -c '. "$1/bin/fm-wake-lib.sh"; printf "%s\n" "$FM_WAKE_QUEUE_LOCK"' \
    _ "$ROOT"
}
