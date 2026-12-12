# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-copy-sweep.test.sh.

make_world() {  # <name>
  W="$TMP_ROOT/$1"
  HOMED="$W/home"
  TH="$W/th"
  SLOT="$TH/pool1/1/repo"
  FAKEBIN="$W/fakebin"
  mkdir -p "$HOMED/state" "$HOMED/config" "$HOMED/data" "$TH/pool1/1" "$FAKEBIN"
  fm_git_init_commit "$SLOT"
  fm_git_add_origin "$SLOT" "$W/origin.git"
  git -C "$SLOT" fetch -q origin
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$SLOT" > "$TH/pool1/treehouse-state.json"
  : > "$W/du-table"
  install_fakes
}

install_fakes() {
  cat > "$FAKEBIN/lsof" <<'EOF'
#!/usr/bin/env bash
[ -z "${FAKE_LSOF_SLEEP:-}" ] || sleep "$FAKE_LSOF_SLEEP"
[ -n "${FAKE_LSOF_CWD:-}" ] || exit 0
printf 'p4242\nfcwd\nn%s\n' "$FAKE_LSOF_CWD"
EOF
  cat > "$FAKEBIN/uptime" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_UPTIME_STYLE:-mac}" = linux ]; then
  printf ' 10:00:00 up 1 day,  1 user,  load average: %s, 1.00, 1.00\n' "${FAKE_LOAD:-0.50}"
else
  printf '10:00  up 1 day,  1 user,  load averages: %s 1.00 1.00\n' "${FAKE_LOAD:-0.50}"
fi
EOF
  cat > "$FAKEBIN/nice" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_NICE_LOG"
[ "$1" = -n ] && [ "$2" = 20 ] || exit 99
shift 2
exec "$@"
EOF
  cat > "$FAKEBIN/du" <<'EOF'
#!/usr/bin/env bash
path=${*: -1}
mkdir -p "$FAKE_DU_ACTIVE"
: > "$FAKE_DU_ACTIVE/$$"
find "$FAKE_DU_ACTIVE" -type f | wc -l | tr -d ' ' >> "$FAKE_DU_LOG.conc"
# FAKE_DU_HANG_AFTER=<n>: finish the first n calls at once, then hang past the bound.
if [ -n "${FAKE_DU_HANG_AFTER:-}" ]; then
  finished=0
  [ ! -f "$FAKE_DU_LOG" ] || finished=$(wc -l < "$FAKE_DU_LOG" | tr -d ' ')
  [ "$finished" -lt "$FAKE_DU_HANG_AFTER" ] || sleep 30
else
  sleep 0.05
fi
rm -f "$FAKE_DU_ACTIVE/$$"
printf '%s\n' "$path" >> "$FAKE_DU_LOG"
kib=$(awk -F '\t' -v p="$path" '$1 == p { print $2 }' "$FAKE_DU_TABLE")
case "$path" in */nested-copy-preserved|*/nested-copy-preserved/*) kib=${kib:-${FAKE_DU_PRESERVED_KIB:-}} ;; esac
printf '%s\t%s\n' "${kib:-100}" "$path"
EOF
  cat > "$FAKEBIN/git" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_DRIVER:-0}" = 1 ]; then
  printf '%s\n' "$*" >> "$FAKE_GIT_LOG.driver"
else
  printf '%s\n' "$*" >> "$FAKE_GIT_LOG"
fi
case " $* " in
  *" worktree list "*)
    [ -z "${FAKE_GIT_FAIL_LIST:-}" ] || exit 128
    if [ -n "${FAKE_GIT_FAIL_LIST_AFTER:-}" ]; then
      count=$(cat "$FAKE_GIT_LOG.list-count" 2>/dev/null || printf 0)
      count=$((count + 1))
      printf '%s\n' "$count" > "$FAKE_GIT_LOG.list-count"
      [ "$count" -le "$FAKE_GIT_FAIL_LIST_AFTER" ] || exit 128
    fi
    if [ -n "${FAKE_GIT_FAIL_LIST_FILE:-}" ] && [ -f "$FAKE_GIT_FAIL_LIST_FILE" ]; then
      exit 128
    fi
    if [ -n "${FAKE_GIT_PARTIAL_LIST_FILE:-}" ] && [ -f "$FAKE_GIT_PARTIAL_LIST_FILE" ]; then
      copy=$(cat "$FAKE_GIT_PARTIAL_LIST_FILE")
      rm -f "$FAKE_GIT_PARTIAL_LIST_FILE"
      printf '%s\n' "$copy" >> "$FAKE_GIT_PARTIAL_LIST_FILE.log"
      printf 'worktree %s\0' "$copy"
      exit 128
    fi
    ;;
  *" worktree remove "*)
    if [ -n "${FAKE_GIT_FAIL_REMOVE:-}" ]; then
      echo "fatal: injected failure" >&2
      exit 1
    fi
    ;;
  *" status "*)
    [ -z "${FAKE_GIT_SLEEP_STATUS:-}" ] || sleep "$FAKE_GIT_SLEEP_STATUS"
    ;;
  *" rev-parse --git-dir "*)
    [ -z "${FAKE_GIT_SLEEP_ENUM:-}" ] || sleep "$FAKE_GIT_SLEEP_ENUM"
    ;;
  *" rev-parse --show-toplevel "*)
    [ -z "${FAKE_GIT_SLEEP_HOME:-}" ] || sleep "$FAKE_GIT_SLEEP_HOME"
    ;;
  *" rev-parse HEAD "*)
    [ -z "${FAKE_GIT_HEAD_HOOK:-}" ] || bash "$FAKE_GIT_HEAD_HOOK" "$@"
    ;;
  *" rev-parse --absolute-git-dir "*)
    [ -z "${FAKE_GIT_SLEEP_ABSDIR:-}" ] || sleep "$FAKE_GIT_SLEEP_ABSDIR"
    ;;
  *" ls-files "*)
    if [ -n "${FAKE_GIT_FAIL_LSFILES:-}" ]; then
      echo "fatal: injected ls-files failure" >&2
      exit 128
    fi
    ;;
esac
exec "$FAKE_REAL_GIT" "$@"
EOF
  cat > "$FAKEBIN/rm" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_RM_LOG"
exec "$FAKE_REAL_RM" "$@"
EOF
  cat > "$FAKEBIN/treehouse" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_TREEHOUSE_LOG"
exit 0
EOF
  chmod +x "$FAKEBIN"/*
}

# Replaces the calling subshell with the sweep in the current world, so $! of a
# backgrounded `( sweep_cmd ... ) &` is the sweep's own pid.
sweep_cmd() {
  exec env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    PATH="$FAKEBIN:$ORIGINAL_PATH" FAKE_REAL_GIT="$REAL_GIT" FAKE_REAL_RM="$REAL_RM" \
    FM_HOME="$HOMED" FM_COPY_SWEEP_TREEHOUSE_ROOT="$TH" \
    FAKE_DU_TABLE="$W/du-table" FAKE_DU_LOG="$W/du.log" FAKE_DU_ACTIVE="$W/du-active" \
    FAKE_NICE_LOG="$W/nice.log" FAKE_GIT_LOG="$W/git.log" FAKE_RM_LOG="$W/rm.log" \
    FAKE_TREEHOUSE_LOG="$W/treehouse.log" \
    "$SWEEP" "$@"
}

# Runs the sweep in the current world; sets OUT and RC.
run_sweep() {
  RC=0
  OUT=$( ( sweep_cmd "$@" ) 2>&1) || RC=$?
  sweep_observe "$@"
}

# With FM_RETAINED_EVIDENCE=<file>, one line per sweep run, written by the run itself:
# the form (report or --apply), exit status, the class the sweep gave the nested copy
# named "locked", whether that copy is still on disk and registered, the closeout
# driver's call count, this home's retention receipts (count and a hash of their
# bytes), other homes' receipts (count and hash), and whether the run listed a
# RECEIPT-CLEARED line. Nothing here changes what a test asserts.
sweep_observe() {
  [ -n "${FM_RETAINED_EVIDENCE:-}" ] || return 0
  local fn test_name=unknown form=report arg calls=0 mine others copy class present registered cleared=no
  for fn in "${FUNCNAME[@]}"; do
    case "$fn" in test_*) test_name=$fn; break ;; esac
  done
  for arg in "$@"; do [ "$arg" != --apply ] || form=apply; done
  copy=$SLOT/.claude/worktrees/locked
  class=$(printf '%s\n' "$OUT" | awk -F '\t' -v p="$copy" '$3 == p { print $1 }' | head -n 1)
  present=gone; [ ! -e "$copy" ] || present=present
  registered=no; git -C "$SLOT" worktree list --porcelain 2>/dev/null | grep -qxF "worktree $copy" && registered=yes
  [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
  mine="$(find "$HOMED/data/copy-sweep/retained" -type f 2>/dev/null | wc -l | tr -d ' ') sha256=$(find "$HOMED/data/copy-sweep/retained" -type f -exec shasum -a 256 {} + 2>/dev/null | awk '{print $1}' | LC_ALL=C sort | shasum -a 256 | cut -c1-16)"
  others="$(find "$W"/lane-*/data/copy-sweep/retained -type f 2>/dev/null | wc -l | tr -d ' ') sha256=$(find "$W"/lane-*/data/copy-sweep/retained -type f -exec shasum -a 256 {} + 2>/dev/null | awk '{print $1}' | LC_ALL=C sort | shasum -a 256 | cut -c1-16)"
  case "$OUT" in *RECEIPT-CLEARED*) cleared=yes ;; esac
  printf '%s | case=%s | form=%s | exit=%s | class=%s | copy=%s registered=%s | driver-calls=%s | own-receipts=%s | other-home-receipts=%s | receipt-cleared=%s\n' \
    "$test_name" "${W##*/}" "$form" "$RC" "${class:-none}" "$present" "$registered" "$calls" "$mine" "$others" "$cleared" >> "$FM_RETAINED_EVIDENCE"
  return 0
}

# add_copy <name>: a nested copy of the slot on branch fm/<name>, one commit,
# pushed to the origin and landed: clean, in the default branch, nobody's.
add_copy() {
  local name=$1 copy="$SLOT/.claude/worktrees/$1"
  git -C "$SLOT" worktree add -q -b "fm/$name" "$copy"
  printf '%s\n' "$name" > "$copy/$name.txt"
  git -C "$copy" add "$name.txt"
  git -C "$copy" commit -qm "$name"
  git -C "$copy" push -q origin "fm/$name"
  land_content "$copy"
}

# land_content <copy>: the origin's main gains <copy>'s HEAD content as one
# squash commit, as a merged pull request leaves it, and <copy>'s repository
# fetches it. The copy's own commits stay off main.
land_content() {
  local copy=$1 base tree
  base=$(git -C "$copy" rev-parse refs/remotes/origin/main)
  tree=$(git -C "$copy" merge-tree --write-tree "$base" HEAD)
  git -C "$copy" push -q origin "$(git -C "$copy" commit-tree "$tree" -p "$base" -m "land ${copy##*/}"):refs/heads/main"
  git -C "$copy" fetch -q origin
}

copy_path() { printf '%s\n' "$SLOT/.claude/worktrees/$1"; }

# A file listing and the sha256 of every file, so "byte-identical" is literal.
snap() {  # <dir>
  local dir=$1
  (
    cd "$dir" || exit 1
    find . -print | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
  )
}

class_of() {  # <name> -> class of nested copy <name> in $OUT
  printf '%s\n' "$OUT" | awk -F '\t' -v p="$(copy_path "$1")" '$3 == p { print $1 }'
}

assert_class() {  # <name> <class>
  local got
  got=$(class_of "$1")
  [ "$got" = "$2" ] || fail "copy $1 should be $2, got '${got:-none}': $OUT"
}

registered() {  # <name> -> 0 when the slot still registers the copy
  git -C "$SLOT" worktree list --porcelain | grep -qxF "worktree $(copy_path "$1")"
}

du_calls() { [ -f "$W/du.log" ] && wc -l < "$W/du.log" | tr -d ' ' || printf '0\n'; }

# The classes the matrix needs, one copy of each.
make_matrix() {  # <name>
  make_world "$1"
  add_copy reap
  add_copy dirty
  printf 'scratch\n' > "$(copy_path dirty)/untracked.txt"
  add_copy unpushed
  git -C "$SLOT" worktree add -q -b fm/unpushed-extra "$SLOT/.claude/worktrees/unpushed2"
  printf 'x\n' > "$SLOT/.claude/worktrees/unpushed2/local.txt"
  git -C "$SLOT/.claude/worktrees/unpushed2" add local.txt
  git -C "$SLOT/.claude/worktrees/unpushed2" commit -qm local-only
  printf 'y\n' > "$(copy_path unpushed)/local.txt"
  git -C "$(copy_path unpushed)" add local.txt
  git -C "$(copy_path unpushed)" commit -qm local-only
  add_copy live
  fm_write_meta "$HOMED/state/live-task.meta" "worktree=$(copy_path live)" "kind=ship"
  add_copy orphan
  printf 'garbage\n' > "$(copy_path orphan)/.git"
  add_copy locked
  git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$(copy_path locked)"
  add_copy proc
}

take_snapshots() {  # <suffix> <names...>
  local suffix=$1 name
  shift
  for name in "$@"; do
    snap "$(copy_path "$name")" > "$W/snap-$name-$suffix"
    local admin
    admin=$(git -C "$(copy_path "$name")" rev-parse --absolute-git-dir 2>/dev/null) || admin=
    if [ -n "$admin" ] && [ -f "$admin/locked" ]; then
      shasum -a 256 "$admin/locked" >> "$W/snap-$name-$suffix"
    fi
  done
}

assert_untouched() {  # <names...>: before and after snapshots match
  local name
  for name in "$@"; do
    cmp -s "$W/snap-$name-before" "$W/snap-$name-after" \
      || fail "copy $name is no longer byte-identical: $(diff "$W/snap-$name-before" "$W/snap-$name-after" | head -5)"
    registered "$name" || fail "copy $name is no longer registered with its clone"
  done
}
