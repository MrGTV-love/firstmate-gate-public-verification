# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-spawn-real-treehouse.test.sh.

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_test_require_real_treehouse get-lease

TMP_ROOT=$(fm_test_tmproot fm-spawn-real-treehouse)
# Every spawn in this file runs with its detached home-summary refresh stubbed (tests/fixtures.sh fm_test_spawn_script).
export FM_TEST_STUB_SUMMARY_REFRESH=1
# shellcheck source=tests/fm-spawn-pool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-spawn-pool-helpers.sh"

# --- a copy that already carries another holder's lease: the REAL treehouse on a scratch pool ----------------
# The pool, its state file and every lease come from the installed treehouse binary (one scratch TREEHOUSE_ROOT per case,
# never a real pool). Only the pane is faked: the stub tmux enters the copies in the order SKIP_SLOTS names, which is how a
# get hands a copy whose lease was recovered while the pane stood in it (the shell was inside, so Treehouse kept the lease).
REAL_TREEHOUSE=$(command -v treehouse 2>/dev/null || true)

# real_th <treehouse args...>: the real binary, in the case's project, against the case's scratch pool.
real_th() {
  (cd "$PROJECT_DIR" && TREEHOUSE_ROOT="$CASE_DIR/th-root" "$REAL_TREEHOUSE" "$@")
}

# make_real_pool_case <name> <id> <count>: make_case plus <count> real pool slots in hand-out order (REAL_SLOTS), all
# returned to the pool (unleased, clean). Then the stub tmux (SKIP_SLOTS) and a treehouse stand-in that logs each call and
# runs the real binary. FM_TEST_FORGE_LEASE makes `lease` print the refusal text with no pool change at all.
make_real_pool_case() {
  local name=$1 id=$2 count=$3 rec n slot
  rec=$(make_case "$name" "$id")
  read_case_record "$rec"
  REAL_SLOTS=()
  for ((n = 1; n <= count; n++)); do
    slot=$(real_th get --lease --lease-holder "seed-$n" 2>/dev/null) || fail "the real treehouse did not make slot $n"
    REAL_SLOTS+=("$(CDPATH='' cd -- "$slot" && pwd -P)")
  done
  for slot in "${REAL_SLOTS[@]}"; do
    real_th return "$slot" >/dev/null 2>&1 || fail "the real treehouse did not return $slot"
  done
  SKIP_SLOTS=("${REAL_SLOTS[@]}")
  install_real_treehouse
}

# pool_state_file <slot>: the pool's state file for a slot.
pool_state_file() { printf '%s/treehouse-state.json\n' "$(dirname "$(dirname "$1")")"; }

# install_real_treehouse: needs SKIP_SLOTS (hand-out order), CASE_DIR, FAKEBIN_DIR and PROJECT_DIR.
install_real_treehouse() {
  POOL_DIR=${SKIP_SLOTS[0]}
  make_skip_transport
  cat > "$FAKEBIN_DIR/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$SKIP_LOG'
if [ "\${1:-}" = pool-dir ] && [ -n "\${FM_TEST_POOLDIR:-}" ]; then
  case "\$FM_TEST_POOLDIR" in
    fail) echo 'error: pool-dir failed' >&2; exit 1 ;;
    print:*) printf '%s\\n' "\${FM_TEST_POOLDIR#print:}"; exit 0 ;;
  esac
fi
if [ "\${1:-}" = lease ] && [ -n "\${FM_TEST_FORGE_LEASE:-}" ]; then
  echo 'worktree 1 is already leased (holder: "recovered: state file was corrupt or truncated; verify before reuse")' >&2
  exit 1
fi
TREEHOUSE_ROOT='$CASE_DIR/th-root' exec '$REAL_TREEHOUSE' "\$@"
SH
  chmod +x "$FAKEBIN_DIR/treehouse"
}

# make_recovered_lease <slot>...: leave tracked work in each slot, then truncate the pool's state file and let the real
# treehouse rebuild it, which gives every slot of the pool the recovered lease. Treehouse never frees a recovered lease by
# itself (`treehouse return --all` skips it); it stays until it is returned by name or acknowledged with
# `treehouse lease --recover`. So only the named slots keep it: each OTHER slot of the case (REAL_SLOTS) that still carries
# it is returned by name here, with `treehouse return`, in this private pool. The named slots are checked in the state
# before the spawn runs, and each other slot is checked to be free.
make_recovered_lease() {
  local state slot holder other named
  state=$(pool_state_file "$1")
  for slot in "$@"; do printf 'work in progress\n' >> "$slot/README.md"; done
  head -c 150 "$state" > "$state.cut" || fail "the pool state could not be truncated"
  mv "$state.cut" "$state" || fail "the truncated pool state could not be put in place"
  real_th status >/dev/null 2>&1
  for other in "${REAL_SLOTS[@]}"; do
    named=0
    for slot in "$@"; do [ "$slot" != "$other" ] || named=1; done
    [ "$named" = 0 ] || continue
    holder=$(state_entry "$other" | jq -r '.lease_holder // empty')
    case "$holder" in
      recovered:*) real_th return "$other" >/dev/null 2>&1 || fail "the real treehouse did not return $other by name" ;;
    esac
    [ "$(state_entry "$other" | jq -r '.leased // false')" = false ] || fail "slot $other is still leased after the rebuild"
  done
  for slot in "$@"; do
    holder=$(state_entry "$slot" | jq -r '.lease_holder // empty')
    case "$holder" in recovered:*) ;; *) fail "slot $slot has no recovered lease in the pool state (holder: '${holder:-none}')" ;; esac
  done
}

# state_entry <slot>: every entry of the slot's path in the pool's state file, as the exact bytes they have there (the file is
# read in binary, so LF and CRLF differ, and nothing is re-serialized). Fails when no entry is found. Callers keep
# the bytes in a file (save_entry) and compare with cmp.
state_entry() {
  python3 - "$(pool_state_file "$1")" "$1" <<'PY'
import json, sys
text = open(sys.argv[1], "rb").read().decode("utf-8")
dec = json.JSONDecoder()
i = text.index("[", text.index('"worktrees"')) + 1
found = 0
while True:
    while text[i] in " \t\r\n,":
        i += 1
    if text[i] == "]":
        break
    obj, j = dec.raw_decode(text, i)
    if obj.get("path") == sys.argv[2]:
        sys.stdout.buffer.write(text[i:j].encode("utf-8"))
        found += 1
    i = j
sys.exit(0 if found >= 1 else 1)
PY
}

# save_entry <slot> <file>: keep the slot's raw state entry in <file>.
save_entry() { state_entry "$1" > "$2" || fail "the state entry of $1 could not be read"; }

# slot_neighbourhood <slot>: the files beside the checkout in its slot folder (a claim file would show up here) with their
# bytes, so a replaced marker with other content is a change too.
# A file whose checksum cannot be made fails the reading (exit 1); it is never printed as an empty field.
slot_neighbourhood() {
  local dir f sum
  dir=$(dirname "$1")
  for f in "$dir"/.[!.]* "$dir"/*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    if [ -f "$f" ]; then
      sum=$(shasum -a 256 < "$f") && [ -n "$sum" ] || return 1
      printf '%s %s\n' "${f##*/}" "$sum"
    else
      printf '%s\n' "${f##*/}"
    fi
  done
}

# tree_stat_digest <slot>: what a write cannot restore. One line with the path, its kind, mode, inode, size, mtime and ctime in
# NANOSECONDS, and the sha256 of its bytes (a symlink: its target), for:
#   - EVERY file and folder of the slot folder (the checkout, the claim marker beside it, whatever else is there) and of the
#     copy's own Git administration folder (HEAD, index, its logs);
#   - the pool state file the copy's state entry is read from (pool_state_file);
#   - every loose ref FILE of the shared Git folder outside refs/remotes/ (refs/heads, refs/tags and any other namespace).
# ctime is set by the kernel on every write, chmod, rename and unlink in or of the entry; no user can set it, so a write that
# puts the bytes, the mode and the mtime back still changes it, with or without immutable flags on the host. A failed stat,
# read or checksum FAILS the digest (exit 1), never an empty field. Left to the logical comparisons only: refs/remotes/*
# (another copy's work legitimately refreshes them), packed-refs, and the folders of the shared refs (a ref another copy
# creates or updates there changes them); own_digest compares every ref but refs/remotes/* by value and assert_untouched
# the copy's raw state entry by bytes.
tree_stat_digest() {
  local gitdir common
  gitdir=$(git -C "$1" rev-parse --absolute-git-dir) || return 1
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir) || return 1
  [ -n "$gitdir" ] && [ -n "$common" ] || return 1
  python3 - "$(dirname "$1")" "$gitdir" "$(pool_state_file "$1")" "$common/refs" <<'PY'
import hashlib, os, stat, sys

def line(path):
    st = os.lstat(path)
    kind = "d" if stat.S_ISDIR(st.st_mode) else "l" if stat.S_ISLNK(st.st_mode) else "f" if stat.S_ISREG(st.st_mode) else "o"
    if kind == "f":
        h = hashlib.sha256()
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        digest = h.hexdigest()
    elif kind == "l":
        digest = os.readlink(path)
    else:
        digest = "-"
    return "%s\t%s\t%o\t%d\t%d\t%d\t%d\t%s" % (path, kind, stat.S_IMODE(st.st_mode), st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns, digest)

def fail(err):
    raise err

slot_dir, gitdir, state, refs = sys.argv[1:]
out = []
for root in (slot_dir, gitdir):
    out.append(line(root))
    for cur, dirs, files in os.walk(root, followlinks=False, onerror=fail):
        for name in sorted(dirs) + sorted(files):
            out.append(line(os.path.join(cur, name)))
out.append(line(state))
for cur, dirs, files in os.walk(refs, followlinks=False, onerror=fail):
    if cur == refs:
        dirs[:] = [d for d in dirs if d != "remotes"]
    for name in sorted(files):
        out.append(line(os.path.join(cur, name)))
print("STATSTART")
print("\n".join(sorted(set(out))))
print("STATEND")
PY
}

# own_digest <slot>: slot_digest without refs/remotes/*, the one allowed difference (remote-tracking refs live in the shared Git
# directory and are refreshed for the copy the spawn takes, exactly as a spawn with no skipped slot refreshes them), then the
# raw index file's checksum, then tree_stat_digest. Every part's own exit status is checked before its text is printed, so a
# failed read or checksum can never print as an empty field that equals another empty field.
own_digest() {
  local all gitdir idx stat refs
  all=$(slot_digest "$1") || return 1
  refs=$(printf '%s\n' "$all" | grep -v '^refs/remotes/' || [ "$?" = 1 ]) || return 1
  printf '%s\n' "$refs"
  # The raw index file as well (its bytes, not only what git reads from it): a version or ordering change is a change.
  gitdir=$(git -C "$1" rev-parse --absolute-git-dir) || return 1
  [ -f "$gitdir/index" ] || return 1
  idx=$(shasum -a 256 < "$gitdir/index") || return 1
  [ -n "$idx" ] || return 1
  printf 'RAWINDEX %s\n' "$idx"
  stat=$(tree_stat_digest "$1") || return 1
  [ -n "$stat" ] || return 1
  printf '%s\n' "$stat"
}

# assert_entry_unchanged <slot> <entry-file> <label>: the slot's raw state entry still equals the bytes kept in <entry-file>.
assert_entry_unchanged() {
  state_entry "$1" > "$2.after" || fail "$3: the slot's state entry could not be read"
  cmp -s "$2" "$2.after" || fail "$3: the slot's state entry changed"
}

# assert_untouched <slot> <own-digest> <entry-file> <neighbourhood> <label> [<after-digest>]: nothing about the passed-over copy
# changed - files, HEAD, every ref but refs/remotes/*, the raw state entry (cmp against <entry-file>) and lease, the files beside
# it, and the bytes, inode, mtime and ctime in nanoseconds of every file and folder of the slot folder and of its own Git
# folder, of the pool state file and of every loose ref file outside refs/remotes/ (tree_stat_digest).
assert_untouched() {
  local slot=$1 digest=$2 entry=$3 beside=$4 label=$5 after after_entry after_beside
  # A case that makes the copy read-only or immutable and puts the modes back afterwards (the marker case) takes its own
  # reading BEFORE it restores them, since restoring is itself a ctime change, and passes it as the sixth argument.
  if [ "$#" -ge 6 ]; then after=$6; else after=$(own_digest "$slot") || fail "$label: the copy could not be read"; fi
  [ "$after" = "$digest" ] || fail "$label: the copy changed"$'\n'"$(diff <(printf '%s\n' "$digest") <(printf '%s\n' "$after") | head -20)"
  after_entry="$entry.after"
  state_entry "$slot" > "$after_entry" || fail "$label: the slot's state entry could not be read"
  cmp -s "$entry" "$after_entry" || fail "$label: the slot's state entry changed"
  after_beside=$(slot_neighbourhood "$slot") || fail "$label: the slot folder could not be read"
  [ "$after_beside" = "$beside" ] || fail "$label: the slot folder's contents changed"
}

# run_marker_case_in <tmp-root> <bin-first-on-path> <spawn-bash-env>: the marker case, unchanged, in its own case root, with
# <bin-first-on-path> ahead of PATH and <spawn-bash-env> as the spawn's BASH_ENV. Run it in a command substitution: a case
# that fails exits.
run_marker_case_in() {
  # shellcheck disable=SC2034
  local TMP_ROOT=$1 PATH="$2:$PATH" FM_TEST_MARKER_BASH_ENV=$3
  test_a_foreign_claim_marker_beside_a_passed_over_copy_is_never_touched
}

# R2-1 and F3: the pool state must show ONE consistent row for the copy. A second row for it - the same name or path, or a
# different name with a differently spelled path (a symlink) to the same directory, whatever the holders and their order -
# means no row can be read out of it. On a DIRTY copy the spawn is refused before any claim, exactly as for a clean copy
# (R2-2 below); the case asserts the refusal, that nothing launched, no get beyond the first, no claim marker and no record.
# make_conflicting_state <variant>: edit the case's pool state (REAL_SLOTS[0] has its recovered lease) into the variant.
make_conflicting_state() {
  local variant=$1 state alias_dir rows_before
  state=$(pool_state_file "${REAL_SLOTS[0]}")
  rows_before=$(jq '.worktrees | length' "$state")
  alias_dir="$CASE_DIR/alias-links"
  mkdir -p "$alias_dir"
  ln -s "${REAL_SLOTS[0]}" "$alias_dir/alias"
  # shellcheck disable=SC2016 # the $w, $h and $a in these jq programs are jq variables, not shell expansions
  case "$variant" in
    recovered-then-other) jq '.worktrees |= (. as $w | [$w[0], ($w[0] | .lease_holder = "other-task")] + $w[1:])' "$state" > "$state.new" ;;
    other-then-recovered) jq '.worktrees |= (. as $w | [($w[0] | .lease_holder = "other-task"), $w[0]] + $w[1:])' "$state" > "$state.new" ;;
    own-then-other) jq --arg h "firstmate-skipped:$ID_FOR_STATE" '.worktrees |= (. as $w | [($w[0] | .lease_holder = $h), ($w[0] | .lease_holder = "other-task")] + $w[1:])' "$state" > "$state.new" ;;
    other-then-own) jq --arg h "firstmate-skipped:$ID_FOR_STATE" '.worktrees |= (. as $w | [($w[0] | .lease_holder = "other-task"), ($w[0] | .lease_holder = $h)] + $w[1:])' "$state" > "$state.new" ;;
    alias-other-other) jq --arg a "$alias_dir/alias" '.worktrees |= (. as $w | [($w[0] | .lease_holder = "other-task"), ($w[0] | .name = "alias" | .path = $a | .lease_holder = "other-task-two")] + $w[1:])' "$state" > "$state.new" ;;
    alias-own-first) jq --arg a "$alias_dir/alias" --arg h "firstmate-skipped:$ID_FOR_STATE" '.worktrees |= (. as $w | [($w[0] | .name = "alias" | .path = $a | .lease_holder = $h), ($w[0] | .lease_holder = "other-task")] + $w[1:])' "$state" > "$state.new" ;;
    alias-own-last) jq --arg a "$alias_dir/alias" --arg h "firstmate-skipped:$ID_FOR_STATE" '.worktrees |= (. as $w | [($w[0] | .lease_holder = "other-task"), ($w[0] | .name = "alias" | .path = $a | .lease_holder = $h)] + $w[1:])' "$state" > "$state.new" ;;
    *) fail "unknown conflict variant $variant" ;;
  esac
  mv "$state.new" "$state" || fail "$variant: the conflicting state could not be put in place"
  [ "$(jq '.worktrees | length' "$state")" -gt "$rows_before" ] || fail "$variant: the state does not hold a second row for the slot"
}

assert_refused_before_any_claim() { # <out> <status> <label> <slot>
  local out=$1 status=$2 label=$3 slot=$4
  [ "$status" -ne 0 ] || fail "$label: the spawn went on although the pool state is not one consistent record for the copy"$'\n'"$out"
  assert_contains "$out" "does not show copy" "$label: the refusal was not the pool-state refusal"$'\n'"$out"
  assert_no_launch "$CASE_DIR/launch.log"
  [ "$(cat "$CASE_DIR/get-count")" = 1 ] || fail "$label: another copy was requested"
  [ ! -e "$(dirname "$slot")/.fm-slot-owner" ] || fail "$label: a claim marker was written beside the copy"
  [ ! -f "$HOME_DIR/data/$ID_FOR_STATE/skipped-copies.tsv" ] || fail "$label: a conflicting record was written up as a pass-over"
}

# make_leased_value_state <json-value>: the copy's one row gets that value for its leased key (a string, a number, null).
make_leased_value_state() {
  local state
  state=$(pool_state_file "${REAL_SLOTS[0]}")
  jq --argjson v "$1" '.worktrees[0].leased = $v' "$state" > "$state.new" || fail "the leased value $1 could not be set"
  mv "$state.new" "$state" || fail "the leased value $1 could not be put in place"
}

# make_conflicting_state_clean <variant> <id>: the conflicting state on a copy that is clean and unleased (no recovered lease).
make_conflicting_state_clean() {
  local variant=$1 state
  state=$(pool_state_file "${REAL_SLOTS[0]}")
  # An unleased row to build on: lease it to other-task first, so every variant starts from a leased row, then edit.
  real_th lease --path "${REAL_SLOTS[0]}" --lease-holder other-task >/dev/null 2>&1 || fail "the lease for the clean-copy variant could not be made"
  make_conflicting_state "$variant"
  # The copy itself stays clean: nothing was written to its files.
  [ -z "$(git -C "${REAL_SLOTS[0]}" status --porcelain)" ] || fail "the clean-copy variant has work in it"
}

# R4-1 / R4-5 mechanism A: no row of a state file is read as a classification (passed over OR claimed) unless the WHOLE file
# passes the strict proof (bin/fm-task-copy-lib.sh fm_task_copy_pool_state_strict), which reads it exactly as written.
#
# state_case_text <base-state-file> <spec>: the base state's text with one change, written as raw text so a number keeps its
# literal form and a key can appear twice (a JSON tool would normalize both away). <spec> is one of
#   row|<n>|<key>|<literal>       set (or add) <key> of row <n> to <literal>
#   rowdel|<n>|<key>              remove <key> from row <n>
#   dupbefore|<n>|<key>|<literal> put <key>: <literal> into row <n> just before its existing <key>
#   dupafter|<n>|<key>|<literal>  put <key>: <literal> into row <n> just after its existing <key>
#   top|<key>|<literal>           set (or add) <key> of the document to <literal>
#   raw|<shape>                   bom, trailing, twodocs, empty, array, nan, badutf8, unchanged
state_case_text() {
  python3 -I - "$1" "$2" <<'PY'
import json, sys

class Obj(list):
    pass

class Raw:
    def __init__(self, text):
        self.text = text

def render(v):
    if isinstance(v, Raw):
        return v.text
    if isinstance(v, Obj):
        return "{" + ", ".join(json.dumps(k) + ": " + render(x) for k, x in v) + "}"
    if isinstance(v, list):
        return "[" + ", ".join(render(x) for x in v) + "]"
    return json.dumps(v)

def put(obj, key, lit):
    for i, (k, _) in enumerate(obj):
        if k == key:
            obj[i] = (key, Raw(lit))
            return
    obj.append((key, Raw(lit)))

base = open(sys.argv[1], "rb").read()
spec = sys.argv[2].split("|", 3)
out = sys.stdout.buffer
if spec[0] == "raw":
    shape = spec[1]
    doc = {
        "unchanged": base,
        "bom": b"\xef\xbb\xbf" + base,
        "trailing": base + b" trailing",
        "twodocs": base + base,
        "empty": b"",
        "array": b"[]",
        "nan": base.replace(b'"worktrees"', b'"nan_field": NaN, "worktrees"', 1),
        "badutf8": base.replace(b'"worktrees"', b'"bad": "\xff", "worktrees"', 1),
    }[shape]
    out.write(doc)
    sys.exit(0)
doc = json.loads(base, object_pairs_hook=Obj)
if spec[0] == "top":
    put(doc, spec[1], spec[2])
else:
    rows = dict(doc)["worktrees"]
    row = rows[int(spec[1])]
    key = spec[2]
    if spec[0] == "row":
        put(row, key, spec[3])
    elif spec[0] == "rowdel":
        row[:] = [(k, v) for k, v in row if k != key]
    else:
        at = [k for k, _ in row].index(key)
        row.insert(at if spec[0] == "dupbefore" else at + 1, (key, Raw(spec[3])))
out.write(render(doc).encode("utf-8"))
PY
}

# strict_verdict <state-file>: valid or refused, from the strict proof itself.
strict_verdict() {
  if (. "$ROOT/bin/fm-task-copy-lib.sh"; fm_task_copy_pool_state_strict "$1") >/dev/null 2>&1; then echo valid; else echo refused; fi
}

# cli_verdict <state-file> <base-file>: kept or corrupt, from the real treehouse CLI, which reads the state in the case's
# scratch pool (`treehouse status`). A state the CLI cannot read as written is one it refuses outright (an unsupported
# version) or rebuilds from the copies on disk, and a rebuilt state has a new row for every copy, each with a new created_at.
# A state it reads keeps the created_at of each row the case did not change. Neither the CLI's message nor this home's
# reading of the case decides it.
cli_verdict() {
  local after
  real_th status >/dev/null 2>&1 || { echo corrupt; return 0; }
  after=$(jq -r '.worktrees[].created_at' "$1" 2>/dev/null) || { echo corrupt; return 0; }
  if grep -Fxq -f <(jq -r '.worktrees[].created_at' "$2") <(printf '%s\n' "$after"); then echo kept; else echo corrupt; fi
}

# mutate_state <spec>: apply a state_case_text spec to the pool state of the case's first copy, in place.
mutate_state() {
  local state
  state=$(pool_state_file "${REAL_SLOTS[0]}")
  state_case_text "$state" "$1" > "$state.new" || fail "$1: the state could not be edited"
  mv "$state.new" "$state" || fail "$1: the edited state could not be put in place"
}

# restore_rewrite <file>: overwrite <file> in place with other bytes, then write its own bytes back and set its mtime back to
# the nanosecond: the bytes, the inode, the mode and the mtime are as they were, and only the ctime the kernel set differs.
# Fails when the bytes or the mtime are not back, and when the ctime did not change: then the host shows no write and the
# case could show nothing, so it must not pass.
restore_rewrite() {
  python3 - "$1" <<'PY'
import os, sys
p = sys.argv[1]
before = os.stat(p)
data = open(p, "rb").read()
with open(p, "wb") as fh:
    fh.write(b"temporary bytes\n")
with open(p, "wb") as fh:
    fh.write(data)
os.utime(p, ns=(before.st_atime_ns, before.st_mtime_ns))
after = os.stat(p)
if open(p, "rb").read() != data or after.st_mtime_ns != before.st_mtime_ns or after.st_ino != before.st_ino:
    sys.exit("the bytes, the inode or the mtime of %s did not come back" % p)
if after.st_ctime_ns == before.st_ctime_ns:
    sys.exit("inconclusive: the host did not change the ctime of %s on a write" % p)
PY
}

# install_state_read_hook <slot>: a python3 on the spawn's PATH that counts in $CASE_DIR/state-reads each python3 run naming
# <slot>'s pool state file as an argument (one reading of that file), and runs FM_TEST_STATE_READ_BEFORE and
# FM_TEST_STATE_READ_AFTER as shell text, with that reading's number in $n, just before and just after it. Every other run is
# the real python3, unchanged. It lets a case change the pool state between two of the spawn's own readings, as a treehouse
# command run elsewhere can: Treehouse writes its state under its own lock, which the spawn does not hold.
install_state_read_hook() {
  local state real_py
  state=$(pool_state_file "$1")
  real_py=$(command -v python3) || fail "python3 is not installed"
  echo 0 > "$CASE_DIR/state-reads"
  cat > "$FAKEBIN_DIR/python3" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  [ "\$arg" = '$state' ] || continue
  n=\$(( \$(cat '$CASE_DIR/state-reads') + 1 ))
  echo "\$n" > '$CASE_DIR/state-reads'
  [ -z "\${FM_TEST_STATE_READ_BEFORE:-}" ] || eval "\$FM_TEST_STATE_READ_BEFORE" </dev/null
  rc=0
  '$real_py' "\$@" || rc=\$?
  [ -z "\${FM_TEST_STATE_READ_AFTER:-}" ] || eval "\$FM_TEST_STATE_READ_AFTER" </dev/null
  exit "\$rc"
done
exec '$real_py' "\$@"
SH
  chmod +x "$FAKEBIN_DIR/python3"
}

# write_state_change <name> <jq-filter>: a script $CASE_DIR/<name> that rewrites the pool state of REAL_SLOTS in place with
# <jq-filter> ($slot is the first slot's path), as a hook runs it.
write_state_change() {
  local state
  state=$(pool_state_file "${REAL_SLOTS[0]}")
  cat > "$CASE_DIR/$1" <<SH
#!/usr/bin/env bash
jq --arg slot '${REAL_SLOTS[0]}' '$2' '$state' > '$CASE_DIR/$1.next' && cat '$CASE_DIR/$1.next' > '$state'
SH
  chmod +x "$CASE_DIR/$1"
}

# install_window_log <log>: the case's tmux answers new-window with a window id and logs each new-window and kill-window
# call and each interrupt key sent, so a case sees whether the spawn closed or interrupted the pane it created. Every other
# call goes to the fixture's tmux stub.
install_window_log() {
  local log=$1 inner="$FAKEBIN_DIR/tmux.fixture"
  mv "$FAKEBIN_DIR/tmux" "$inner" || fail "the tmux stub could not be wrapped"
  cat > "$FAKEBIN_DIR/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  new-window) printf '%s\\n' "\$*" >> '$log'; printf '@41\\n'; exit 0 ;;
  kill-window) printf '%s\\n' "\$*" >> '$log'; exit 0 ;;
  send-keys) [ "\${!#}" != C-c ] || printf '%s\\n' "\$*" >> '$log' ;;
esac
exec '$inner' "\$@"
SH
  chmod +x "$FAKEBIN_DIR/tmux"
}

# run_after_clean_copy_case <claim|base|hold>: a spawn whose pool hands it a copy with a recovered lease (passed over), then a
# clean copy that is accepted and reached. The spawn then refuses at one point after that copy was reached: the claim (the
# claim marker beside the copy is a directory), the base check (under local-only, the copy shows an origin the primary does
# not) or the hold (the copy's idle proof cannot be read, so it is leased in place). The pane must stay open in each case.
run_after_clean_copy_case() {
  local kind=$1 id mode=no-mistakes out status log real_git
  id="pool-pane-after-clean-$kind"
  make_real_pool_case "after-clean-$kind" "$id" 2
  make_recovered_lease "${REAL_SLOTS[0]}"
  log="$CASE_DIR/window.log"; : > "$log"
  install_window_log "$log"
  real_git=$(command -v git)
  case "$kind" in
    claim) mkdir "$(dirname "${REAL_SLOTS[1]}")/.fm-slot-owner" || fail "the claim marker could not be made" ;;
    base)
      mode=local-only
      cat > "$FAKEBIN_DIR/git" <<SH
#!/usr/bin/env bash
case "\$*" in *"${REAL_SLOTS[1]}"*' config '*) exit 1 ;; esac
exec '$real_git' "\$@"
SH
      chmod +x "$FAKEBIN_DIR/git"
      ;;
    hold)
      cat > "$FAKEBIN_DIR/git" <<SH
#!/usr/bin/env bash
case "\$*" in *"${REAL_SLOTS[1]}"*' status '*) exit 1 ;; esac
exec '$real_git' "\$@"
SH
      chmod +x "$FAKEBIN_DIR/git"
      ;;
  esac
  out=$(FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" BASH_ENV="${FM_TEST_PANE_BASH_ENV:-/dev/null}" run_spawn "$id" --mode "$mode" --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "$kind: a worker was admitted"
  assert_no_launch "$CASE_DIR/launch.log"
  [ "$(cat "$CASE_DIR/get-count")" = 2 ] || fail "$kind: treehouse get was not typed exactly twice"$'\n'"$out"
  assert_grep "${REAL_SLOTS[0]}" "$HOME_DIR/data/$id/skipped-copies.tsv" "$kind: the passed-over copy was not recorded"
  case "$kind" in
    claim) assert_contains "$out" "could not claim Treehouse pool slot" "$kind: the spawn did not refuse at the claim" ;;
    base) assert_contains "$out" "qualification disagree" "$kind: the spawn did not refuse at the base check" ;;
    hold) assert_grep "firstmate-skipped:$id" "$HOME_DIR/data/$id/skipped-copies.tsv" "$kind: the reached copy was not held" ;;
  esac
  grep -Fq 'new-window' "$log" || fail "$kind: the spawn created no pane, so its close could not be observed"
  ! grep -Fq 'kill-window' "$log" || fail "$kind: the spawn closed the pane after a clean copy was reached: $(cat "$log")"
}
