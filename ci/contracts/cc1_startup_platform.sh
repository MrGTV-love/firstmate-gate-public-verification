#!/usr/bin/env bash
# CC1 — Startup & Platform coverage contract (stock macOS Bash 3.2 & Linux).
# Verifies:
#   1. Fresh checkout startup acquires lock without truncation or read-only mode.
#   2. Contended live lock puts startup into read-only mode cleanly.
#   3. Fork-free helpers and AGENTS.md pointer helper pass under /bin/bash.
#   4. Real private-socket tmux backend smoke executes without skipping.
#   5. Process budget wrapper executes real child command.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

for req in git jq python3 tmux ps; do
  if ! command -v "$req" >/dev/null 2>&1; then
    printf 'CI_OUTAGE: missing required tool: %s\n' "$req" >&2
    exit 30
  fi
done

REAL_PS="$(command -v ps)"
if [ -x /bin/bash ]; then
  BASH_BIN=/bin/bash
else
  BASH_BIN="$(command -v bash)"
fi
TRUE_BIN="$(command -v true)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fm-cc1.XXXXXX")"
HOLDER_PID=
cleanup() {
  if [ -n "$HOLDER_PID" ]; then
    kill "$HOLDER_PID" 2>/dev/null || true
    wait "$HOLDER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

fail() {
  printf 'CC1 FAIL: %s\n' "$*" >&2
  exit 10
}

# Build isolated fresh git repo & empty FM_HOME for sub-checks 1 & 2.
w_home="$WORK_DIR/home"
w_fakebin="$WORK_DIR/fakebin"
mkdir -p "$w_home/state" "$w_home/data" "$w_home/config" "$w_home/projects" "$w_fakebin"
git -C "$w_home" init -q >/dev/null 2>&1
git -C "$w_home" config user.email "cc1@example.com"
git -C "$w_home" config user.name "CC1"

# Offline fake tool shims scoped strictly to sub-checks 1 & 2.
for stub in tmux node chrome-devtools-axi gh treehouse no-mistakes; do
  cat > "$w_fakebin/$stub" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$w_fakebin/$stub"
done

cat > "$w_fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf '0.1.29\n'
  exit 0
fi
exit 0
SH
chmod +x "$w_fakebin/gh-axi"

cat > "$w_fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf '0.1.80\n'
  exit 0
fi
exit 0
SH
chmod +x "$w_fakebin/lavish-axi"

cat > "$w_fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '0.2.6\n'; exit 0 ;;
  list) printf '{"items":[]}\n'; exit 0 ;;
  ready) printf 'ready[0]{id,title}\n'; exit 0 ;;
esac
exit 0
SH
chmod +x "$w_fakebin/tasks-axi"

cat > "$w_fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
REAL_PS="$REAL_PS"
SH
cat >> "$w_fakebin/ps" <<'SH'
pid=
previous=
for argument in "$@"; do
  [ "$previous" = "-p" ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '/usr/local/bin/claude\n'
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf 'claude\n'
    else
      printf 'bash\n'
    fi
    exit 0
    ;;
  *"ppid="*)
    "$REAL_PS" -o ppid= -p "$pid"
    exit $?
    ;;
esac
"$REAL_PS" "$@"
SH
chmod +x "$w_fakebin/ps"

# Sub-check 1: Fresh startup acquires lock without truncation or read-only banner.
out1="$WORK_DIR/start1.out"
err1="$WORK_DIR/start1.err"
rc1=0
PATH="$w_fakebin:$PATH" \
  FM_HOME="$w_home" \
  FM_GATE_REFUSE_BYPASS=1 \
  FM_MODEL_FRESHNESS=0 \
  FM_GITHUB_ACCOUNTING=0 \
  FM_DURATION_FILE=off \
  FM_MEMORY_GUARD_BIN="$TRUE_BIN" \
  FM_FAKE_HARNESS_PID="$$" \
  "$BASH_BIN" "$ROOT/bin/fm-session-start.sh" >"$out1" 2>"$err1" || rc1=$?

if [ "$rc1" -ne 0 ]; then
  cat "$out1" "$err1" >&2
  fail "sub-check 1: bin/fm-session-start.sh exited $rc1 on fresh home"
fi
if grep -q 'STARTUP TRUNCATED - SESSION START' "$out1"; then
  cat "$out1" >&2
  fail "sub-check 1: fresh startup emitted STARTUP TRUNCATED banner"
fi
if ! grep -Eq 'FM_SESSION_START|FLEET|SESSION' "$out1"; then
  cat "$out1" >&2
  fail "sub-check 1: fresh startup missing session header"
fi
if ! grep -q 'lock acquired:' "$out1"; then
  cat "$out1" >&2
  fail "sub-check 1: fresh startup did not report lock acquired:"
fi
if grep -q 'READ-ONLY SESSION' "$out1"; then
  cat "$out1" >&2
  fail "sub-check 1: fresh startup unexpectedly entered READ-ONLY SESSION"
fi

# Sub-check 2: Live lock holder forces read-only mode cleanly.
sleep 30 &
HOLDER_PID=$!
printf '%s\n' "$HOLDER_PID" > "$w_home/state/.lock"

out2="$WORK_DIR/start2.out"
err2="$WORK_DIR/start2.err"
rc2=0
PATH="$w_fakebin:$PATH" \
  FM_HOME="$w_home" \
  FM_GATE_REFUSE_BYPASS=1 \
  FM_MODEL_FRESHNESS=0 \
  FM_GITHUB_ACCOUNTING=0 \
  FM_DURATION_FILE=off \
  FM_MEMORY_GUARD_BIN="$TRUE_BIN" \
  FM_FAKE_HARNESS_PID="$$" \
  FM_FAKE_LIVE_HOLDER_PID="$HOLDER_PID" \
  "$BASH_BIN" "$ROOT/bin/fm-session-start.sh" >"$out2" 2>"$err2" || rc2=$?

kill "$HOLDER_PID" 2>/dev/null || true
wait "$HOLDER_PID" 2>/dev/null || true
HOLDER_PID=

if [ "$rc2" -ne 0 ]; then
  cat "$out2" "$err2" >&2
  fail "sub-check 2: contended bin/fm-session-start.sh exited $rc2"
fi
if grep -q 'STARTUP TRUNCATED - SESSION START' "$out2"; then
  cat "$out2" >&2
  fail "sub-check 2: contended startup emitted STARTUP TRUNCATED banner"
fi
if ! grep -q 'READ-ONLY SESSION' "$out2"; then
  cat "$out2" >&2
  fail "sub-check 2: contended startup missing READ-ONLY SESSION banner"
fi
if ! grep -q 'another live firstmate session holds the lock' "$out2"; then
  cat "$out2" >&2
  fail "sub-check 2: contended startup missing live-holder diagnostic"
fi

# Sub-check 3: Fork-free helpers and AGENTS.md pointer helper under stock bash.
"$BASH_BIN" "$ROOT/tests/fm-fork-free-helpers.test.sh" || fail "sub-check 3: fm-fork-free-helpers.test.sh failed"
"$BASH_BIN" "$ROOT/tests/fm-ensure-agents-md.test.sh" || fail "sub-check 3: fm-ensure-agents-md.test.sh failed"

# Sub-check 4: Real private-socket tmux backend smoke (real tmux, not fakebin).
tmux_out="$WORK_DIR/tmux.out"
rc4=0
"$BASH_BIN" "$ROOT/tests/fm-backend-tmux-smoke.test.sh" >"$tmux_out" 2>&1 || rc4=$?
if [ "$rc4" -ne 0 ]; then
  cat "$tmux_out" >&2
  fail "sub-check 4: fm-backend-tmux-smoke.test.sh exited $rc4"
fi
if grep -q '^[[:space:]]*skip:' "$tmux_out"; then
  cat "$tmux_out" >&2
  printf 'CI_OUTAGE: sub-check 4 tmux smoke skipped\n' >&2
  exit 30
fi

# Sub-check 5: Real process budget execution.
budget_out="$("$BASH_BIN" "$ROOT/bin/fm-proc-budget.sh" --own-procs 32 -- "$BASH_BIN" -c 'printf "budget-ok\n"')" \
  || fail "sub-check 5: fm-proc-budget.sh failed"
case "$budget_out" in
  *budget-ok*) ;;
  *) fail "sub-check 5: expected budget-ok in output, got: $budget_out" ;;
esac

printf 'CC1 PASS: startup, contended lock, helpers, real tmux, and proc-budget verified\n'
