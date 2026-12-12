# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-project-capacity.test.sh.

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  fm_test_brief "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise project capacity admission.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

# A Firstmate home with its own backlog (when tasks-axi is installed) and a
# brief for every named task.
make_home() {  # <home> [task-id...]
  local home=$1 id
  shift
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' codex > "$home/config/crew-harness"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$home/data/backlog.md"
    cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  for id in "$@"; do
    write_brief "$home" "$id"
    add_item "$home" "$id"
  done
}

# A case: one home, a project clone with an origin, and fake tmux/treehouse
# that record every call so a deferral can be proved to have created nothing.
make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  printf '%s\n' "$$" > "$case_dir/pane-pid"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case_dir=${FM_FAKE_CALL_LOG%/*}

tmux_target_arg() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -t) printf '%s\n' "${2:-}"; return 0 ;;
      -t*) printf '%s\n' "${1#-t}"; return 0 ;;
    esac
    shift
  done
}

tmux_target_matches_list() {  # <file> <env-list> <target>
  local file=$1 env_list=$2 target=$3 wname=${3#*:}
  if [ -f "$file" ]; then
    { [ -n "$target" ] && grep -Fqx -- "$target" "$file"; } \
      || { [ -n "$wname" ] && grep -Fqx -- "$wname" "$file"; } && return 0
  fi
  if [ -n "$env_list" ]; then
    case " $env_list " in
      *" $target "*|*" $wname "*) return 0 ;;
    esac
  fi
  return 1
}

tmux_pane_command_for_target() {  # <target>
  local target=$1
  if tmux_target_matches_list "$case_dir/unreadable-windows" "${FM_FAKE_UNREADABLE_WINDOWS:-}" "$target"; then
    return 0
  elif tmux_target_matches_list "$case_dir/dead-windows" "${FM_FAKE_DEAD_WINDOWS:-}" "$target"; then
    printf 'zsh\n'
  elif tmux_target_matches_list "$case_dir/ambiguous-windows" "${FM_FAKE_AMBIGUOUS_WINDOWS:-}" "$target"; then
    printf 'python3\n'
  else
    printf 'codex\n'
  fi
}

tmux_list_session_windows() {  # <session>
  local ses=$1 meta win line wname
  for meta in "$case_dir"/*/state/*.meta; do
    [ -f "$meta" ] || continue
    win=
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in window=*) win=${line#window=} ;; esac
    done < "$meta"
    [ -n "$win" ] || continue
    case "$win" in
      "$ses":*)
        wname=${win#*:}
        tmux_target_matches_list "$case_dir/missing-windows" "${FM_FAKE_MISSING_WINDOWS:-}" "$win" && continue
        printf '%s\n' "$wname"
        ;;
    esac
  done
}

case "$*" in
  *"#{pane_current_path}"*)
    printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
    # A spawn that is told to hold waits here, after its capacity check and
    # while it still holds the project lock, until the test releases it.
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      : > "$FM_FAKE_HOLD.reached"
      i=0
      while [ ! -f "$FM_FAKE_HOLD.release" ]; do
        i=$((i + 1))
        [ "$i" -lt 400 ] || exit 1
        sleep 0.05
      done
    fi
    if [ -n "${FM_FAKE_CHECK_HOLDS:-}" ] \
       && ! grep -q '^start=.* operation=teardown retire$' "$FM_FAKE_CHECK_HOLDS" 2>/dev/null; then
      echo "later spawn overtook the earlier queued teardown" >&2
      exit 1
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac

case "${1:-}" in
  list-windows)
    # Read-only inventory probe: do not log to $FM_FAKE_CALL_LOG.
    target=$(tmux_target_arg "$@")
    case "$target" in
      =*) tmux_list_session_windows "${target#=}" ;;
    esac
    exit 0
    ;;
  list-panes)
    # Read-only inventory probe: do not log to $FM_FAKE_CALL_LOG.
    target=$(tmux_target_arg "$@")
    case "$*" in
      *"#{window_name}|#{pane_id}|#{pane_pid}"*)
        pane_pid=${FM_FAKE_PANE_PID:-}
        [ -n "$pane_pid" ] || [ ! -f "$case_dir/pane-pid" ] || pane_pid=$(cat "$case_dir/pane-pid")
        [ -n "$pane_pid" ] || pane_pid=$$
        while IFS= read -r wname; do
          [ -n "$wname" ] || continue
          printf '%s|%%1|%s\n' "$wname" "$pane_pid"
        done < <(tmux_list_session_windows "${target#=}")
        ;;
      *"#{pane_current_command}"*)
        if tmux_target_matches_list "$case_dir/missing-windows" "${FM_FAKE_MISSING_WINDOWS:-}" "$target"; then
          echo "can't find window: ${target#*:}" >&2
          exit 1
        fi
        tmux_pane_command_for_target "$target"
        ;;
      *"#{pane_pid}"*)
        if ! tmux_target_matches_list "$case_dir/missing-windows" "${FM_FAKE_MISSING_WINDOWS:-}" "$target"; then
          pane_pid=${FM_FAKE_PANE_PID:-}
          [ -n "$pane_pid" ] || [ ! -f "$case_dir/pane-pid" ] || pane_pid=$(cat "$case_dir/pane-pid")
          printf '%s\n' "${pane_pid:-$$}"
        fi
        ;;
    esac
    exit 0
    ;;
  display-message)
    # Read-only probe: do not log to $FM_FAKE_CALL_LOG.
    target=$(tmux_target_arg "$@")
    case "$*" in
      *"#{pane_tty}"*) ;;
      *"#{pane_current_command}"*)
        tmux_pane_command_for_target "$target"
        ;;
      *"#{pane_id}"*) printf '%%1\n' ;;
      *) printf 'firstmate\n' ;;
    esac
    exit 0
    ;;
esac

printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = lease ] && [ "${2:-}" = --help ]; then
  # Capability query only: an installed Treehouse that predates the lease
  # command rejects it as an unknown command.
  if [ -n "${FM_FAKE_NO_LEASE:-}" ]; then
    echo 'Error: unknown command "lease" for "treehouse"' >&2
    exit 1
  fi
  printf 'Usage:\n  treehouse lease <name> [flags]\n\nFlags:\n      --lease-holder string   Optional label recorded as the lease holder\n'
  exit 0
fi
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
case "${1:-}" in
  pool-dir)
    # The installed CLI always names the repository's pool folder: here the
    # folder of the pool state beside its registered slots, or, in a case with
    # no pool, an empty pool folder of the case that holds no copy.
    while IFS= read -r line; do
      case "$line" in "worktree "*) wt=${line#worktree } ;; *) continue ;; esac
      [ -f "${wt%/*/*}/treehouse-state.json" ] || continue
      printf '%s\n' "${wt%/*/*}"
      exit 0
    done < <(git worktree list --porcelain 2>/dev/null)
    mkdir -p "${FM_FAKE_CALL_LOG%/*}/treehouse-pool" || exit 1
    printf '%s\n' "${FM_FAKE_CALL_LOG%/*}/treehouse-pool"
    ;;
  get)
    for a in "$@"; do
      case "$a" in --help|-h) printf 'Usage:\n  treehouse get [flags]\nFlags:\n  --lease\n  --lease-holder string\n'; exit 0 ;; esac
    done
    [ -z "${FM_FAKE_PANE_PATH:-}" ] || printf '%s\n' "$FM_FAKE_PANE_PATH"
    ;;
  status)
    # The pool the repository's registered worktrees live in, as the installed
    # CLI lists it: a name and a path per slot.
    while IFS= read -r line; do
      case "$line" in "worktree "*) wt=${line#worktree } ;; *) continue ;; esac
      [ -f "${wt%/*/*}/treehouse-state.json" ] || continue
      jq -c '[.worktrees[]? | {name, path, lease_holder: (.lease_holder // ""), processes: []}]' "${wt%/*/*}/treehouse-state.json"
      exit 0
    done < <(git worktree list --porcelain 2>/dev/null)
    printf '[]\n'
    ;;
  lease)
    if [ -n "${FM_FAKE_NO_LEASE:-}" ]; then
      echo 'Error: unknown command "lease" for "treehouse"' >&2
      exit 1
    fi
    # The installed CLI resolves the pool from the working directory's
    # repository; model that through the repository's registered worktrees.
    [ "$#" -eq 4 ] && [ "$3" = --lease-holder ] && [ -n "$4" ] || exit 2
    state=
    while IFS= read -r line; do
      case "$line" in "worktree "*) wt=${line#worktree } ;; *) continue ;; esac
      [ -f "${wt%/*/*}/treehouse-state.json" ] || continue
      jq -e --arg name "$2" 'any(.worktrees[]; .name == $name)' "${wt%/*/*}/treehouse-state.json" >/dev/null || continue
      state="${wt%/*/*}/treehouse-state.json"
      break
    done < <(git worktree list --porcelain 2>/dev/null)
    [ -n "$state" ] || { echo "Error: no worktree named \"$2\" in pool" >&2; exit 1; }
    jq --arg name "$2" --arg holder "$4" \
      '(.worktrees[] | select(.name == $name)) |= (.leased = true | .lease_holder = $holder)' \
      "$state" > "$state.next" && mv "$state.next" "$state" || exit 1
    ;;
  return)
    [ -z "${FM_FAKE_RETURN_FAILS:-}" ] || { echo "error: provider refused the return" >&2; exit 1; }
    slot=${@: -1}
    state="${slot%/*/*}/treehouse-state.json"
    if [ -f "$state" ]; then
      jq --arg slot "$slot" '(.worktrees[] | select(.path == $slot)).leased = false' \
        "$state" > "$state.next" && mv "$state.next" "$state" || exit 1
    fi
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  fm_git_init_commit "$case_dir/other-project"
  fm_git_add_origin "$case_dir/other-project" "$case_dir/other-project.origin.git"
  make_home "$case_dir/home" "$@"
  printf '%s\n' "$case_dir"
}

add_item() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

declare_capacity() {  # <home> <line>...
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-capacity"
}

# A live worker already on a project: the record shape bin/fm-spawn.sh
# publishes, with its backlog item In flight so cleanup can close it.
write_live() {  # <home> <id> <project-dir> [extra-line...]
  local home=$1 id=$2 project=$3
  shift 3
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/absent-worktree-$id" \
    "project=$project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "spawn_gen=s-$id" \
    "$@"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

# One isolated worktree per spawn, so every admitted launch has its own copy.
new_worktree() {  # <case-dir> <name>
  git -C "$1/project" worktree add --quiet -b "wt-$2" "$1/wt-$2"
  printf '%s\n' "$1/wt-$2"
}

run_spawn() {  # <case-dir> <home> <pane-path> <args...>
  local case_dir=$1 home=$2 pane=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

spawn_ship() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  [ -n "$pane" ] || pane=$(new_worktree "$case_dir" "$id")
  run_spawn "$case_dir" "$case_dir/home" "$pane" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# Everything a deferred spawn must not have created for <id>; <worktrees-before>
# is worktree_list taken before the spawn.
assert_nothing_created() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 after
  assert_absent "$home/state/$id.meta" "a deferred spawn published a task record for $id"
  assert_absent "$home/data/$id/launch-brief.md" "a deferred spawn rendered a launch brief for $id"
  after=$(call_count "$case_dir")
  [ "$after" -eq "$before" ] ||
    fail "a deferred spawn touched the terminal or worktree pool for $id: $(tail -n +"$((before + 1))" "$case_dir/calls.log")"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a deferred spawn left a git worktree for $id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" "$id")" = queued ] ||
      fail "a deferred spawn moved $id's backlog item: $(row_state "$home" "$id")"
  fi
}

call_count() { wc -l < "$1/calls.log" | tr -d ' '; }

worktree_list() { git -C "$1/project" worktree list --porcelain; }

# --- cases ------------------------------------------------------------------

# The reported incident's shape before any declaration: the project is already
# busy, and nothing caps a further launch. Absent a declaration that stays true.
