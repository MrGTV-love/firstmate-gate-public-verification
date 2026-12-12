#!/usr/bin/env bash
# The process-tree CPU sample on macOS starts no process when the tree can be read
# in this process, and is the ps sample in every other case. Each case runs the real
# keep-going entry point; the count is of ps_table calls, the only door to ps for a
# sample, taken by a wrapper around the loaded runner. A ps shim cannot count here:
# a ps that is not the system's is itself one of the cases that selects the ps sample.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-duration-native-sample)
RUNNER="$ROOT/bin/fm-duration.py"
WRAP="$TMP_ROOT/wrap.py"
CALLS="$TMP_ROOT/ps-calls"
FAILED=0

cat > "$WRAP" <<'PY'
import importlib.util, os, subprocess, sys, threading
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
mode = os.environ.get('FM_TEST_NATIVE', '')
local = threading.local()
def live_non_zombie_lstart(pid):
    res = subprocess.run(['/bin/ps', '-o', 'stat=,lstart=', '-p', str(pid)], capture_output=True, text=True)
    if res.returncode != 0:
        return None
    line = res.stdout.strip()
    if not line:
        return None
    parts = line.split(None, 1)
    if len(parts) < 2:
        return None
    stat_s, lstart_s = parts
    if stat_s.startswith('Z'):
        return None
    return ' '.join(lstart_s.split())

asked_tree_cpu = module.tree_cpu
def tree_cpu(pid, *args, **kwargs):
    prev_pid = getattr(local, 'root_pid', None)
    prev_lstart = getattr(local, 'before_lstart', None)
    local.root_pid = pid
    local.before_lstart = live_non_zombie_lstart(pid)
    try:
        return asked_tree_cpu(pid, *args, **kwargs)
    finally:
        local.root_pid = prev_pid
        local.before_lstart = prev_lstart
module.tree_cpu = tree_cpu

asked = module.ps_table
def ps_table(*args, **kwargs):
    res = asked(*args, **kwargs)
    pid = getattr(local, 'root_pid', None)
    before_id = getattr(local, 'before_lstart', None)
    if pid is None:
        tag = 'other'
    else:
        after_id = live_non_zombie_lstart(pid)
        tag = 'live' if (before_id is not None and after_id == before_id) else 'terminal'
    with open(os.environ['FM_TEST_PS_CALLS'], 'a') as log:
        log.write(f'{tag}\n')
    return res
module.ps_table = ps_table
if mode == 'probe':
    rows = module.native_tree_rows(os.getpid())
    print('rows' if rows is not None else 'none', 'loaded' if module.NATIVE_ROWS['module'] is not None else 'unloaded')
    sys.exit(0)
if mode == 'oracle-race':
    kid = subprocess.Popen(['/bin/sleep', '30'])
    def die_before_fallback(pid):
        kid.kill()
        kid.wait()
        return None
    module.native_tree_rows = die_before_fallback
    module.tree_cpu(kid.pid, {})
    kid2 = subprocess.Popen(['/bin/sleep', '30'])
    try:
        module.native_tree_rows = lambda pid: None
        module.tree_cpu(kid2.pid, {})
    finally:
        kid2.kill()
        kid2.wait()
    sys.exit(0)
if mode == 'off':
    module.native_tree_rows = lambda pid: None
elif mode == 'loadfail':
    module.PROC_INFO = module.PROC_INFO.with_name('no-such-helper.py')
elif mode in ('unreadable', 'partial'):
    module.native_tree_rows(os.getpid())
    info = module.NATIVE_ROWS['module']
    if mode == 'partial':
        def torn():
            raise OSError('process table read is not a whole number of records')
        info.kinfo_table = torn
    else:
        read, me = info.cpu_ticks, os.getpid()
        def cpu_ticks(pid):
            # The runner's own rows stay readable; a member of the command's tree does not.
            if pid != me:
                raise LookupError(pid)
            return read(pid)
        info.cpu_ticks = cpu_ticks
sys.argv = sys.argv[1:]
sys.exit(module.main())
PY

# keep_going <mode> <limit> <command...>: sets RC, PS_CALLS (live samples), and PS_ALL_CALLS.
keep_going() {
  local mode=$1 limit=$2
  shift 2
  : > "$CALLS"
  RC=0
  FM_TEST_NATIVE=$mode FM_TEST_PS_CALLS=$CALLS FM_DURATION_FILE=off FM_HOME="$TMP_ROOT/home" \
    python3 -B "$WRAP" "$RUNNER" keep-going "$limit" -- "$@" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
  PS_CALLS=$(grep -c '^live$' "$CALLS" || true)
  PS_ALL_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
}

# max_silent <mode> <limit> <command...>: the same through run's sampler thread.
max_silent() {
  local mode=$1 limit=$2
  shift 2
  : > "$CALLS"
  RC=0
  FM_TEST_NATIVE=$mode FM_TEST_PS_CALLS=$CALLS FM_DURATION_FILE=off FM_HOME="$TMP_ROOT/home" \
    python3 -B "$WRAP" "$RUNNER" run --max-silent-seconds "$limit" native-sample.test -- "$@" \
    > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
  PS_CALLS=$(grep -c '^live$' "$CALLS" || true)
  PS_ALL_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
}

# progress_check <mode> <pid> <tries>: the watcher's sample site. Each try is one real
# `progress-check` start with a 2 s bound, a second apart; stops at the first verdict
# that is not 0. Sets RC (that verdict, or 0 when every try returned 0) and PS_CALLS (over all tries).
progress_check() {
  local mode=$1 pid=$2 tries=$3 n=0
  : > "$CALLS"
  rm -f "$TMP_ROOT/progress.record"
  RC=0
  while [ "$n" -lt "$tries" ] && [ "$RC" = 0 ]; do  # fixed-wait: product-timeout - each try is one product progress-check with its own 2s bound, at least 1s apart, so slowness adds wall time per try rather than failing
    FM_TEST_NATIVE=$mode FM_TEST_PS_CALLS=$CALLS FM_DURATION_FILE=off FM_HOME="$TMP_ROOT/home" \
      python3 -B "$WRAP" "$RUNNER" progress-check "$TMP_ROOT/progress.record" "$pid" 2 \
      > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
    n=$((n + 1))
    [ "$RC" != 0 ] || sleep 1
  done
  PS_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
  PS_ALL_CALLS=$PS_CALLS
}

check() {  # <description> <test...>
  local what=$1
  shift
  if "$@"; then
    pass "$what"
  else
    printf 'not ok - %s (rc=%s ps_calls=%s all_ps_calls=%s)\n' "$what" "$RC" "$PS_CALLS" "${PS_ALL_CALLS:-$PS_CALLS}" >&2
    FAILED=1
  fi
}

mkdir -p "$TMP_ROOT/home"
BUSY='import time
end = time.monotonic() + 7
while time.monotonic() < end:  # fixed-wait: pacing - CPU-burn fixture for 7s; it decides nothing
    pass'
ZOMBIE='import os, time
if os.fork() == 0:
    os._exit(0)
time.sleep(30)'

# The reader's own rule: the first ps on PATH is the system's, through any link to it.
system_ps_first() {
  local first
  first=$(command -v ps) || return 1
  [ "$first" -ef /bin/ps ] || [ "$first" -ef /usr/bin/ps ]
}

if [ "$(uname -s)" != Darwin ] || ! system_ps_first; then
  # A host with /proc, or with its own ps first on PATH, never asks the in-process reader.
  PROBE=$(FM_TEST_NATIVE=probe FM_TEST_PS_CALLS=$CALLS python3 -B "$WRAP" "$RUNNER")
  RC=0 PS_CALLS=0 PS_ALL_CALLS=0
  check "the in-process reader is not used here ($PROBE)" [ "$PROBE" = 'none unloaded' ]
  exit "$FAILED"
fi

# Count a ps_table call only when the sampled root stays alive and non-zombie, with the same start
# time, across tree_cpu entry and ps_table.
# A run that owns its command can take one last sample between the command's end (or its stop at the
# limit) and its reaping; when the root is then a zombie, that terminal sample goes to ps by the
# reader's rule (about 1 run in 14 on a host at load 100), so counting only live-root samples makes
# the count load-independent: 0 with the in-process reader and at least 1 on every fallback path.
# progress-check samples a tree that outlives each start, so it counts all calls directly.
keep_going '' 3 /bin/sleep 30
check 'an idle tree stops at its limit' [ "$RC" = 124 ]
check 'the idle tree was sampled without a ps start while it lived' [ "$PS_CALLS" = 0 ]

keep_going '' 3 python3 -c "$BUSY"
check 'a tree that burns CPU is not stopped' [ "$RC" = 0 ]
check 'the busy tree was sampled without a ps start while it lived' [ "$PS_CALLS" = 0 ]

# Sensitivity control: without the reader the same run must ask ps, so the zero above is the reader's doing.
keep_going off 3 /bin/sleep 30
check 'control: with the reader off the idle tree still stops' [ "$RC" = 124 ]
check 'control: with the reader off every sample starts ps' [ "$PS_CALLS" -ge 1 ]

keep_going off 3 python3 -c "$BUSY"
check 'control: with the reader off a busy tree is not stopped' [ "$RC" = 0 ]
check 'the busy tree with the reader off was sampled through ps while it lived' [ "$PS_CALLS" -ge 1 ]

keep_going unreadable 3 /bin/sleep 30
check 'a member that cannot be read sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the tree with an unreadable member still stops at its limit' [ "$RC" = 124 ]

keep_going unreadable 3 python3 -c "$BUSY"
check 'a busy tree with an unreadable member is not stopped' [ "$RC" = 0 ]
check 'the busy tree with an unreadable member was sampled through ps while it lived' [ "$PS_CALLS" -ge 1 ]

keep_going partial 3 /bin/sleep 30
check 'a table read that is not whole sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the idle tree still stops after a torn table read' [ "$RC" = 124 ]

keep_going partial 3 python3 -c "$BUSY"
check 'a busy tree is not stopped after a torn table read' [ "$RC" = 0 ]
check 'the busy tree after a torn table read was sampled through ps while it lived' [ "$PS_CALLS" -ge 1 ]

keep_going loadfail 3 /bin/sleep 30
check 'a helper that cannot be loaded sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the idle tree still stops without the helper' [ "$RC" = 124 ]

keep_going loadfail 3 python3 -c "$BUSY"
check 'a busy tree is not stopped without the helper' [ "$RC" = 0 ]
check 'the busy tree without the helper was sampled through ps while it lived' [ "$PS_CALLS" -ge 1 ]

# The zombie fixture is idle by construction (its live member only sleeps), so it has no busy twin.
keep_going '' 3 python3 -c "$ZOMBIE"
check 'a zombie member sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the tree with a zombie member still stops at its limit' [ "$RC" = 124 ]

# Scope: each fallback cause is proven at keep-going above; this entry point reaches the same tree_cpu choice, so it is proven with the reader and with ps (reader off, an unreadable member).
max_silent '' 3 /bin/sleep 30
check 'a silent tree under run --max-silent-seconds stops at its limit' [ "$RC" = 124 ]
check 'the sampler thread sampled it without a ps start while it lived' [ "$PS_CALLS" = 0 ]
max_silent off 5 /bin/sleep 30
check 'control: with the reader off the silent tree still stops at its limit' [ "$RC" = 124 ]
check 'control: with the reader off the sampler thread starts ps for every sample' [ "$PS_CALLS" -ge 1 ]

# --max-silent-seconds bounds silence of the command's output, so a tree that burns CPU without
# output stops at the same limit under either source; that limit has no busy twin to keep.
max_silent unreadable 5 /bin/sleep 30
check 'an unreadable member sends the sampler thread to ps' [ "$PS_CALLS" -ge 1 ]
check 'the silent tree with an unreadable member still stops at its limit' [ "$RC" = 124 ]

# The watcher's site: every progress-check start takes its sample from the same reader.
# Scope: each fallback cause is proven at keep-going above; this entry point reaches the same tree_cpu choice, so it is proven with the reader and with ps (reader off, an unreadable member).
/bin/sleep 120 &
IDLE=$!
progress_check '' "$IDLE" 12
check 'progress-check proves an idle tree made no progress' [ "$RC" = 124 ]
check 'progress-check sampled the idle tree without a ps start' [ "$PS_CALLS" = 0 ]
progress_check off "$IDLE" 12
check 'control: with the reader off progress-check gives the same verdict' [ "$RC" = 124 ]
check 'control: with the reader off progress-check starts ps' [ "$PS_CALLS" -ge 1 ]
progress_check unreadable "$IDLE" 12
check 'progress-check proves an idle tree with an unreadable member made no progress' [ "$RC" = 124 ]
check 'progress-check sampled the idle tree with an unreadable member through ps' [ "$PS_CALLS" -ge 1 ]
kill "$IDLE" 2>/dev/null || true
wait "$IDLE" 2>/dev/null || true
python3 -c 'import time
end = time.monotonic() + 120
while time.monotonic() < end:  # fixed-wait: pacing - CPU-burn fixture keeps the busy tree busy; it decides nothing
    pass' &
SPIN=$!
progress_check '' "$SPIN" 5
check 'progress-check does not call a busy tree stalled' [ "$RC" = 0 ]
check 'progress-check sampled the busy tree without a ps start' [ "$PS_CALLS" = 0 ]
for MODE in off unreadable partial loadfail; do
  progress_check "$MODE" "$SPIN" 4
  check "progress-check ($MODE) does not call a busy tree stalled" [ "$RC" = 0 ]
  check "progress-check ($MODE) sampled the busy tree through ps" [ "$PS_CALLS" -ge 1 ]
done

mkdir -p "$TMP_ROOT/shim"
cat > "$TMP_ROOT/shim/ps" <<SH
#!/bin/sh
echo shim >> "$TMP_ROOT/shim-calls"
exec /bin/ps "\$@"
SH
chmod +x "$TMP_ROOT/shim/ps"
PATH="$TMP_ROOT/shim:$PATH" progress_check '' "$SPIN" 4
check 'progress-check under a ps of the caller does not call a busy tree stalled' [ "$RC" = 0 ]
check 'progress-check under a ps of the caller sampled the busy tree through ps' [ "$PS_CALLS" -ge 1 ]
check 'the spinning child outlived its busy cases' kill -0 "$SPIN"
kill "$SPIN" 2>/dev/null || true
wait "$SPIN" 2>/dev/null || true
: > "$TMP_ROOT/shim-calls"
PATH="$TMP_ROOT/shim:$PATH" keep_going '' 3 /bin/sleep 30
check 'a ps of the caller first on PATH is asked for the sample' [ "$PS_CALLS" -ge 1 ]
check 'that ps ran' [ -s "$TMP_ROOT/shim-calls" ]
check 'the idle tree still stops under that ps' [ "$RC" = 124 ]
PATH="$TMP_ROOT/shim:$PATH" keep_going '' 3 python3 -c "$BUSY"
check 'a busy tree is not stopped under that ps' [ "$RC" = 0 ]
check 'the busy tree under that ps was sampled through ps while it lived' [ "$PS_CALLS" -ge 1 ]
# A link to the system ps first on PATH is still the system ps: the reader takes the sample.
mkdir -p "$TMP_ROOT/link"
ln -s /bin/ps "$TMP_ROOT/link/ps"
PATH="$TMP_ROOT/link:$PATH" keep_going '' 3 /bin/sleep 30
check 'a link to the system ps keeps the sample in-process' [ "$PS_CALLS" = 0 ]
check 'the idle tree still stops under that link' [ "$RC" = 124 ]

# The in-process rows name the same processes, parents and start identities as ps.
EQUAL=$(python3 -B - "$RUNNER" <<'PY'
import importlib.util, os, subprocess, sys, time
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
kids = [subprocess.Popen(['/bin/sleep', '30']), subprocess.Popen(['/bin/sh', '-c', '/bin/sleep 30; :'])]
try:
    time.sleep(0.5)
    rows, table = module.native_tree_rows(kids[1].pid), module.ps_table()
    if rows is None or table is None:
        print('unread')
    else:
        wrong = [pid for pid in rows if pid not in table or rows[pid][0] != table[pid][0] or rows[pid][2] != table[pid][2]]
        # The sh and its sleep: two rows, and the CPU sum of this idle tree equals base's ps and libproc sum.
        base, _ = module.tree_cpu_from_table(kids[1].pid, table, {}, module.darwin_cpu_reader())
        here, _ = module.tree_cpu_from_table(kids[1].pid, rows, {}, None)
        same = base is not None and abs(base - here) < 0.011
        print('equal' if not wrong and len(rows) == 2 and same else f'differ {wrong} rows={len(rows)} base={base} here={here}')
finally:
    for kid in kids:
        kid.kill()
PY
)
RC=0 PS_CALLS=0 PS_ALL_CALLS=0
check "in-process rows equal the ps rows for a live tree ($EQUAL)" [ "$EQUAL" = equal ]

: > "$CALLS"
FM_TEST_NATIVE=oracle-race FM_TEST_PS_CALLS=$CALLS python3 -B "$WRAP" "$RUNNER" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
ORACLE_LINES=$(tr '\n' ' ' < "$CALLS")
PS_CALLS=$(grep -c '^live$' "$CALLS" || true)
PS_ALL_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
check "oracle tags exit-before-fallback as terminal and live fallback as live ($ORACLE_LINES)" \
  [ "$RC:$ORACLE_LINES:$PS_CALLS:$PS_ALL_CALLS" = '0:terminal live :1:2' ]

exit "$FAILED"
