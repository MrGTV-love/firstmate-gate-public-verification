#!/usr/bin/env bash
# fm-send remote-secondmate delivery: the remote inbox leg.
#
# A remote steer is delivered by durable record, never by typing its payload:
# fm-send crosses fm-on.sh to the host-local leg (fm-remote-secondmate-control.sh
# cmd_send), which writes the message idempotently into the remote home's
# steering inbox and rings the remote doorbell best-effort. These tests drive
# the real fm-send + fm-on executables with a stubbed ssh transport that
# EXECUTES the real host-local leg against a seeded remote-home fixture (the
# FM_SSH_BIN seam tests/fm-on.test.sh proves preserves exit status), and pin:
#   1. A remote text steer lands as a durable record in the remote home's
#      steering inbox, marker and corr token in the body, exits 0, and marks
#      the pending-reply expectation delivered at enqueue; a failed doorbell
#      never fails the send.
#   2. Re-running the identical leg is idempotent: an ambiguous transport
#      (executed remotely, then ssh exit 255) makes fm-send retry the same
#      leg once, and the remote inbox holds exactly ONE record afterwards.
#   3. A remote --resolve-key answer closes its decision at enqueue.
#   4. A remote harness-native "/..." steer also rides the inbox: the deleted
#      remote typed-payload plane is gone for every remote text.
#   5. A real remote failure still fails loudly with the remote leg's own
#      stderr and discards the undelivered expectation.
#   6. The deleted exit-3-as-delivered remap is GONE: a nonzero remote leg
#      status is a failure, never reported as delivered.
#   7. Pure transport loss (ssh 255 twice, nothing executed) fails with
#      resend-safe guidance - the deleted "do not resend" trap is gone - and
#      preserves the marked expectation for the record that may have landed.
#   8. A LOCAL typed-plane send (an explicit backend target or harness-native
#      slash) keeps its exit-3 delivered-unconfirmed contract, never closes a
#      --resolve-key decision unconfirmed, and keeps a marked expectation
#      armed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-marker-lib.sh
. "$ROOT/bin/fm-marker-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"

SEND="$ROOT/bin/fm-send.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-remote-delivery)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Stub tmux for the local typed-plane legs: logs literal typed text to
# FM_SEND_LOG. The default composer reads empty (clean submit);
# FM_FAKE_TMUX_PENDING=1 keeps a proven pending composer with no busy footer,
# so the real submit core exhausts its Enter budget and reports the pending
# verdict. The ssh stub counts invocations, logs the wire line, and either
# fails with FM_FAKE_SSH_RC (emitting FM_FAKE_SSH_STDERR as the remote
# stderr), or decodes the entrypoint argv and executes the REAL host-local
# command against the decoded remote home - with FM_FAKE_SSH_AMBIGUOUS=1
# reporting ssh exit 255 after that execution (completion unknown, but the
# remote leg actually ran).
make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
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
      printf '%s' "${1:-}" >> "$FM_SEND_LOG"
      printf 'literal\n' >> "$FM_SEND_LOG.types"
    else
      printf '%s\n' "${1:-}" >> "$FM_SEND_LOG.keys"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_COMMAND:-fakepane}"; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ "${FM_FAKE_TMUX_UNKNOWN_DRAFT:-0}" = 1 ] && [ -s "$FM_SEND_LOG" ]; then
      printf '❯ preface\n ❯ nested draft\n'
    elif [ "${FM_FAKE_TMUX_PENDING:-0}" = 1 ]; then
      printf '╭────────────╮\n│ > steer    │\n╰────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) printf 'win\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
count=$(cat "$FM_SSH_COUNT" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" > "$FM_SSH_COUNT"
printf '%s\n' "$*" >> "$FM_SSH_LOG"
if [ -n "${FM_FAKE_SSH_HANG:-}" ]; then
  # A busy remote lane: the transport attempt never returns on its own. The
  # real sleep, because the stubbed one on PATH returns immediately.
  /bin/sleep "$FM_FAKE_SSH_HANG"
  exit 255
fi
if [ "${FM_FAKE_SSH_AFTER_AMBIGUOUS_RC:-0}" -ne 0 ] && [ "$count" -gt 1 ]; then
  exit "$FM_FAKE_SSH_AFTER_AMBIGUOUS_RC"
fi
if [ "${FM_FAKE_SSH_RC:-0}" -ne 0 ]; then
  [ -z "${FM_FAKE_SSH_STDERR:-}" ] || printf '%s\n' "$FM_FAKE_SSH_STDERR" >&2
  exit "${FM_FAKE_SSH_RC}"
fi
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2  # host, fm-remote-entrypoint.sh
home_b64=$3
argv_b64=$4
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$home_b64")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$argv_b64")
cmd=${rargs[0]}
rc=0
env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" \
  "$FM_REMOTE_CODE_ROOT/bin/$cmd" "${rargs[@]:1}" || rc=$?
if [ "${FM_FAKE_SSH_AMBIGUOUS:-0}" = 1 ] \
  || { [ "${FM_FAKE_SSH_AFTER_AMBIGUOUS_RC:-0}" -ne 0 ] && [ "$count" -eq 1 ]; }; then
  exit 255
fi
exit "$rc"
SH
  chmod +x "$fb/fake-ssh"
  printf '%s\n' "$fb"
}

setup_home() {  # <name> -> echoes a fresh home dir with an empty state/
  local home="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

# A seeded remote secondmate home the executed host-local leg validates and
# writes into: identity marker, Firstmate-checkout shape, and a parent-route
# endpoint record on Herdr in the dedicated fm-remote session.
setup_remote_secondmate_home() {  # <name> -> echoes remote home dir
  local rh="$TMP_ROOT/$1-rhome"
  mkdir -p "$rh/state/parent-route" "$rh/bin"
  printf 'rsm\n' > "$rh/.fm-secondmate-home"
  printf '# remote secondmate home fixture\n' > "$rh/AGENTS.md"
  fm_write_meta "$rh/state/parent-route/rsm.meta" \
    "window=fm-remote:p1" \
    "worktree=-" \
    "project=-" \
    "backend=herdr" \
    "endpoint_task_id=rsm" \
    "harness=claude" \
    "herdr_session=fm-remote" \
    "herdr_workspace_id=w1" \
    "herdr_tab_id=t1" \
    "herdr_pane_id=p1"
  printf '%s\n' "$rh"
}

# A parent home with a remote-secondmate task meta plus the registry row
# fm-on.sh resolves the ssh route from, pointing at <remote-home>.
setup_remote_parent_home() {  # <name> <remote-home> -> echoes home dir
  local home
  home=$(setup_home "$1")
  mkdir -p "$home/data"
  fm_write_meta "$home/state/rsm.meta" \
    "window=fm-remote:p1" \
    "endpoint_task_id=rsm" \
    "harness=claude" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "remote_host=remote-mac" \
    "remote_root=/remote/root" \
    "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" \
    "remote_target=fm-remote:p1"
  cat > "$home/data/secondmates.md" <<EOF
- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $2; scope: remote testing; projects: alpha; added 2026-08-02)
EOF
  printf '%s\n' "$home"
}

remote_inbox_records() {  # <remote-home>
  find "$1/state/parent-route/rsm.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null
}

# assert_one_remote_record_body <remote-home> <corr> <message> <what>: the remote
# steering inbox holds exactly one record, its name is a numeric NNN.msg (the consumer
# reads only those: fm_task_inbox_seq_of, bin/fm-task-inbox-lib.sh), and its body (every
# byte after the record's -- line, read from the file, not through $(...), which would
# drop trailing newlines) is exactly the marked request: the from-firstmate marker, the
# correlation token for <corr>, one space, then <message>, with nothing after it. A record
# with no -- line (an empty file, say) fails.
assert_one_remote_record_body() {
  local recs name got want
  recs=$(remote_inbox_records "$1")
  [ -n "$recs" ] || fail "$4: no record reached the remote steering inbox"
  case "$recs" in *$'\n'*) fail "$4: more than one remote record: $recs" ;; esac
  name=${recs##*/}
  case "${name%.msg}" in
  '' | *[!0-9]*) fail "$4: the remote record $name is not a numeric NNN.msg record the consumer reads" ;;
  esac
  got="$TMP_ROOT/record-body.$$"; want="$TMP_ROOT/record-want.$$"
  fm_task_inbox_body "$recs" > "$got" || fail "$4: the remote record has no body: $(cat "$recs")"
  printf '%s' "${FM_FROMFIRST_MARK}$(fm_pending_reply_corr_token "$2") $3" > "$want"
  cmp -s "$want" "$got" || fail "$4: the remote record's body is not, byte for byte, the request with correlation $2: $(od -c "$got" | head -5)"
}

# The single non-dot pending-reply record in <home>, or empty.
pending_record() {  # <home>
  find "$1/state/pending-replies" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | head -1
}

drain_out() {  # <home>
  FM_STATE_OVERRIDE="$1/state" "$DRAIN" 2>/dev/null
}

send_env() {  # <fakebin> <parent-home> <ssh-log> [extra env...] -- <cmd...>
  local fb=$1 home=$2 ssh_log=$3
  shift 3
  env PATH="$fb:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_SSH_LOG="$ssh_log" \
    FM_SSH_COUNT="$ssh_log.count" FM_REMOTE_CODE_ROOT="$ROOT" \
    "$@"
}

test_remote_steer_lands_in_remote_inbox() {
  local dir fb ssh_log home rhome rc err rec recs body pend
  dir="$TMP_ROOT/remote-inbox"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-inbox)
  home=$(setup_remote_parent_home remote-inbox "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  expect_code 0 "$rc" "a durably recorded remote steer must exit 0: $err"
  assert_grep 'fm-remote-entrypoint.sh' "$ssh_log" "the steer should cross the remote transport"
  recs=$(remote_inbox_records "$rhome")
  [ -n "$recs" ] || fail "the steer must land as a record in the remote steering inbox"
  rec=$(printf '%s\n' "$recs" | head -1)
  body=$(cat "$rec")
  case "$body" in
    *"please rename the metric"*) : ;;
    *) fail "the remote record must carry the steer text: $body" ;;
  esac
  printf '%s' "$body" | grep -Eq 'corr=[a-f0-9]{16}' \
    || fail "the remote record must carry the marked request's corr token: $body"
  case "$body" in
    *"$FM_FROMFIRST_MARK"*) : ;;
    *) fail "the remote record must carry the from-firstmate marker: $body" ;;
  esac
  # The doorbell could not reach the fixture pane (no herdr CLI here); that
  # never fails the send, and the notice still names the durable record.
  assert_contains "$err" "durably recorded" \
    "a failed doorbell must be reported as a notice on a durably sent steer"
  assert_not_contains "$err" "error:" "a durably recorded steer must not carry an error report"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "the marked remote steer must keep its pending-reply expectation"
  [ -n "$(grep '^delivered_epoch=' "$pend" | cut -d= -f2-)" ] \
    || fail "a recorded remote steer must mark the expectation delivered at enqueue: $(cat "$pend")"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = awaiting_report ] \
    || fail "the delivered expectation must await its report: $(cat "$pend")"
  pass "fm-send remote: a text steer lands as a durable remote inbox record and exits 0 at enqueue"
}

test_remote_rerun_is_idempotent() {
  local dir fb ssh_log home rhome rc err count pend corr expected_cmd arg quoted rec ssh_before resend_cmd
  dir="$TMP_ROOT/remote-idem"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-idem)
  home=$(setup_remote_parent_home remote-idem "$rhome")

  # Ambiguous transport: the remote leg executes for real, then ssh reports
  # 255 (completion unknown). fm-send retries the identical leg once; the
  # idempotent remote write must land both executions on the same record.
  rc=0
  (
    cd "$TMP_ROOT" || exit 1
    send_env "$fb" "${home#"$TMP_ROOT/"}" "$ssh_log" FM_FAKE_SSH_AMBIGUOUS=1 \
      "$SEND" rsm "please rename the metric"
  ) >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a twice-lost transport must not claim confirmed delivery"
  [ "$(cat "$ssh_log.count")" = 2 ] \
    || fail "fm-send must retry the identical remote leg exactly once after ssh 255, got $(cat "$ssh_log.count") attempts"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] \
    || fail "re-running the remote leg must dedup onto one record, found $count:"$'\n'"$(remote_inbox_records "$rhome")"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "an unconfirmed remote steer must limit resend safety to correlation reuse"
  assert_not_contains "$err" "do not resend" \
    "the deleted do-not-resend trap must be gone for an unconfirmed remote steer"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "an unconfirmed remote steer must preserve its expectation for the record that may have landed"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the preserved expectation must record unknown delivery: $(cat "$pend")"
  corr=$(fm_pending_reply_get "$pend" corr_id)
  printf -v quoted '%q' "$home"
  expected_cmd="FM_HOME=$quoted FM_PENDING_REPLY_EXISTING_CORR=$corr"
  # The send stated no choice, so the printed resend carries --answers-none, then a
  # lone -- before the message words (fm-send header, "Decision closure").
  for arg in "$SEND" rsm --answers-none -- "please rename the metric"; do
    printf -v quoted '%q' "$arg"
    expected_cmd="$expected_cmd $quoted"
  done
  assert_contains "$err" "$expected_cmd" \
    "double transport loss must print the exact correlation-reusing resend command"

  # A delivered record escalated for a missed report is genuinely stale: the
  # request reached the mate, so the same correlation must never be resent.
  fm_pending_reply_set "$pend" delivered_epoch 4242 \
    || fail "could not mark the fixture expectation delivered"
  fm_pending_reply_set "$pend" phase escalated \
    || fail "could not advance the delivered expectation to the escalated fixture phase"
  ssh_before=$(cat "$ssh_log.count")
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "please rename the metric" >"$dir/stale-resend.out" 2>"$dir/stale-resend.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an explicitly requested non-reusable correlation must fail closed"
  assert_contains "$(cat "$dir/stale-resend.err")" "refusing to mint a replacement correlation" \
    "a stale explicit correlation must explain that no replacement was minted"
  [ "$(cat "$ssh_log.count")" = "$ssh_before" ] \
    || fail "a stale explicit correlation reached the remote transport"
  [ "$(find "$home/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a stale explicit correlation minted a replacement expectation"
  [ "$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a stale explicit correlation created another remote record"
  # The watcher escalates an unknown delivery as soon as it sees it, so the
  # printed resend routinely meets an escalated but still undelivered record;
  # that record stays the owner's to resend under the same correlation.
  fm_pending_reply_set "$pend" delivered_epoch "" \
    || fail "could not restore the undelivered fixture expectation"
  [ "$(fm_pending_reply_get "$pend" phase)" = escalated ] \
    || fail "the undelivered fixture expectation must remain escalated before the resend"

  resend_cmd=$(tail -1 "$dir/err")
  rc=0
  (
    unset FM_HOME
    env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_SEND_SETTLE=0 \
      FM_SSH_BIN="$fb/fake-ssh" FM_SSH_LOG="$ssh_log" \
      FM_SSH_COUNT="$ssh_log.count" FM_REMOTE_CODE_ROOT="$ROOT" \
      bash -c "$resend_cmd"
  ) >"$dir/resend.out" 2>"$dir/resend.err" || rc=$?
  expect_code 0 "$rc" "the printed correlation-reusing resend must succeed without an inherited FM_HOME"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the correlation-reusing resend must leave exactly one remote record, found $count"
  rec=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | head -1)
  grep -F "corr=$corr" "$rec" >/dev/null \
    || fail "the deduplicated remote record did not preserve correlation $corr"
  [ -n "$(fm_pending_reply_get "$pend" delivered_epoch)" ] \
    || fail "the successful resend did not confirm pending-reply delivery: $(cat "$pend")"
  [ "$(fm_pending_reply_get "$pend" phase)" = awaiting_report ] \
    || fail "the successful resend did not restore awaiting_report: $(cat "$pend")"
  pass "fm-send remote: the printed correlation-reusing resend deduplicates onto the same record"
}

# lost_remote_request <fakebin> <home> <ssh-log> <dir> <fm-send args...>:
# send through a twice-lost transport (completion unknown, nothing landed),
# then let the real pending-reply escalation open the request's reserved
# blocker. Sets LOST_CORR, LOST_KEY and LOST_RESEND (the printed command).
lost_remote_request() {
  local fb=$1 home=$2 ssh_log=$3 dir=$4 rc=0 pend; shift 4
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=255 \
    "$SEND" "$@" >"$dir/lost.out" 2>"$dir/lost.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "setup: a twice-lost transport must not claim delivery"
  LOST_RESEND=$(tail -1 "$dir/lost.err")
  case "$LOST_RESEND" in
    *FM_PENDING_REPLY_EXISTING_CORR=*) : ;;
    *) fail "setup: the lost delivery must print the correlation resend: $(cat "$dir/lost.err")" ;;
  esac
  pend=$(pending_record "$home")
  LOST_CORR=$(fm_pending_reply_get "$pend" corr_id)
  LOST_KEY=pending-reply-$LOST_CORR
  # shellcheck disable=SC2016 # the child bash expands its positional arguments
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=255 \
    bash -c '. "$1/bin/fm-pending-reply-lib.sh"; fm_pending_reply_maybe_escalate "$2" "$3"' _ "$ROOT" "$home/state" "$LOST_CORR" \
    >/dev/null 2>&1 || true
  assert_contains "$(drain_out "$home")" "[key=$LOST_KEY]" "setup: the real escalation opens $LOST_KEY: $(cat "$home/state/rsm.status")"
}

run_printed_resend() {  # <fakebin> <ssh-log> <command> <out-prefix>
  local fb=$1 ssh_log=$2 cmd=$3 out=$4
  (
    unset FM_HOME
    env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_SEND_SETTLE=0 \
      FM_SSH_BIN="$fb/fake-ssh" FM_SSH_LOG="$ssh_log" \
      FM_SSH_COUNT="$ssh_log.count" FM_REMOTE_CODE_ROOT="$ROOT" \
      bash -c "$cmd"
  ) >"$out.out" 2>"$out.err"
}

# The correlation-reusing resend has no exception from the choice rule: the
# command fm-send prints carries the choice the original send made, so it
# passes the rule like any send (fm-send header, "Decision closure"). A
# no-choice send with that correlation - a different body, a fire-and-forget
# send, or the same body without the printed choice - is refused like any
# no-choice send, and the refusal lists every open key, the request's own
# reserved blocker included (review N2).
test_remote_printed_resend_survives_real_escalation() {
  local dir fb ssh_log home rhome rc corr key count faf_text blocker_row
  dir="$TMP_ROOT/remote-escalated-resend"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-escalated-resend)
  home=$(setup_remote_parent_home remote-escalated-resend "$rhome")
  printf 'working: watching the remote domain\n' > "$home/state/rsm.status"
  lost_remote_request "$fb" "$home" "$ssh_log" "$dir" rsm "please rename the metric"
  corr=$LOST_CORR; key=$LOST_KEY
  # The request's own blocker is the one open decision now; its whole row (written by
  # the real escalation) is kept for the check after the resend.
  fm_test_fold "$home/state/rsm.status"
  case "$FM_TEST_FOLD" in
    *$'\n'*) fail "setup: more than one open decision after the escalation: $FM_TEST_FOLD" ;;
    "$key"$'\t'"blocked"$'\t'?*) blocker_row=$FM_TEST_FOLD ;;
    *) fail "setup: the escalation did not leave $key open as blocked: $FM_TEST_FOLD" ;;
  esac
  case "$LOST_RESEND" in
    *" rsm --answers-none -- please\ rename\ the\ metric") : ;;
    *) fail "a send that stated no choice must be printed with --answers-none after the target, then -- and the message: $LOST_RESEND" ;;
  esac

  # N2: a no-choice send with the correlation while another key is open too
  # refuses and lists both open keys with their verbs.
  printf 'needs-decision [key=other-call]: pick a metric name\n' >> "$home/state/rsm.status"
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "please rename the metric" >"$dir/both.out" 2>"$dir/both.err" || rc=$?
  expect_code 1 "$rc" "a no-choice send with the correlation and two open keys refuses"
  assert_contains "$(cat "$dir/both.err")" "[key=$key] blocked" "the refusal lists the request's own reserved blocker"
  assert_contains "$(cat "$dir/both.err")" "[key=other-call] needs-decision" "the refusal lists the other open key"
  [ -z "$(remote_inbox_records "$rhome")" ] || fail "the refused send reached the remote inbox"
  printf 'resolved [key=other-call]: answered: settled elsewhere\n' >> "$home/state/rsm.status"

  # The reviewer's counterexamples: a different body, and fire-and-forget
  # sends (different or same body), with the correlation and no choice.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "use metric_v2 instead" >"$dir/diff.out" 2>"$dir/diff.err" || rc=$?
  expect_code 1 "$rc" "a different body with the correlation and no choice must refuse: $(cat "$dir/diff.err")"
  assert_contains "$(cat "$dir/diff.err")" "[key=$key] blocked" "the different body's refusal lists the blocker"
  for faf_text in "use metric_v2 instead" "please rename the metric"; do
    rc=0
    send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
      "$SEND" rsm --fire-and-forget 0123456789abcdef "$faf_text" >"$dir/faf.out" 2>"$dir/faf.err" || rc=$?
    expect_code 1 "$rc" "a fire-and-forget send with the correlation and no choice must refuse ('$faf_text'): $(cat "$dir/faf.err")"
    assert_contains "$(cat "$dir/faf.err")" "[key=$key] blocked" "the fire-and-forget refusal lists the blocker"
  done
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR=0123456789abcdef \
    "$SEND" rsm "please rename the metric" >"$dir/foreign.out" 2>"$dir/foreign.err" || rc=$?
  expect_code 1 "$rc" "a correlation with no record for this task refuses"
  [ -z "$(remote_inbox_records "$rhome")" ] || fail "a refused counterexample reached the remote inbox: $(remote_inbox_records "$rhome")"
  assert_contains "$(drain_out "$home")" "[key=$key]" "the blocker stays open after the refused counterexamples"

  # The printed command, as printed, passes the ordinary rule and lands once.
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/resend" || rc=$?
  expect_code 0 "$rc" "the printed correlation resend must be accepted: $(cat "$dir/resend.err")"
  assert_one_remote_record_body "$rhome" "$corr" "please rename the metric" "the printed escalated resend"
  # Deduplicated: running the printed command again reaches the transport (the fake ssh
  # logs one line per call) and lands no second record; a refusal before the transport
  # would leave the log as it was and fail here.
  local calls_before
  calls_before=$(grep -c 'fm-remote-entrypoint.sh' "$ssh_log" || true)
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/again" || rc=$?
  [ "$(grep -c 'fm-remote-entrypoint.sh' "$ssh_log" || true)" -gt "$calls_before" ] \
    || fail "the second printed resend never reached the remote transport (exit $rc): $(cat "$dir/again.err")"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "a second run of the printed resend must deduplicate, found $count records (exit $rc): $(cat "$dir/again.err")"
  # fm-send closes nothing for the library-owned blocker.
  if grep -F "resolved [key=$key]" "$home/state/rsm.status" >/dev/null; then
    fail "fm-send closed the library-owned blocker: $(cat "$home/state/rsm.status")"
  fi
  fm_test_fold "$home/state/rsm.status"
  [ "$FM_TEST_FOLD" = "$blocker_row" ] \
    || fail "after the resend the fold must hold exactly the blocker row, unchanged: $FM_TEST_FOLD"
  pass "fm-send remote: the printed resend carries --answers-none and lands once; no-choice sends with the correlation refuse and list every open key"
}

# The printed resend repeats the original send's own choice: a keyed answer is
# printed with its --resolve-key and closes that key when the resend lands; a
# none-send is printed with its one --answers-none.
test_remote_printed_resend_carries_the_original_choice() {
  local dir fb ssh_log home rhome rc blocker_row
  dir="$TMP_ROOT/remote-resend-choice"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-resend-choice)
  home=$(setup_remote_parent_home remote-resend-choice "$rhome")
  printf 'needs-decision [key=metric-name]: which name for the metric\n' > "$home/state/rsm.status"
  lost_remote_request "$fb" "$home" "$ssh_log" "$dir" rsm --resolve-key metric-name "use net_revenue"
  case "$LOST_RESEND" in
    *" rsm --resolve-key metric-name -- use\ net_revenue") : ;;
    *) fail "a keyed answer must be printed with its own --resolve-key, then -- and the message, and nothing else added: $LOST_RESEND" ;;
  esac
  assert_contains "$(drain_out "$home")" "[key=metric-name]" "the unconfirmed keyed answer closed nothing"
  # The fold before the resend: metric-name first (opened first), then the request's
  # own blocker, whose row (written by the real escalation) is kept for the check after.
  fm_test_fold "$home/state/rsm.status"
  case "$FM_TEST_FOLD" in
    "metric-name"$'\t'"needs-decision"$'\t'"which name for the metric"$'\n'"$LOST_KEY"$'\t'*) blocker_row=${FM_TEST_FOLD#*$'\n'} ;;
    *) fail "setup: the fold before the resend is not metric-name then $LOST_KEY: $FM_TEST_FOLD" ;;
  esac
  case "$blocker_row" in *$'\n'*) fail "setup: more than two open decisions before the resend: $FM_TEST_FOLD" ;; esac
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/keyed" || rc=$?
  expect_code 0 "$rc" "the printed keyed resend is accepted: $(cat "$dir/keyed.err")"
  assert_one_remote_record_body "$rhome" "$LOST_CORR" "use net_revenue" "the printed keyed resend"
  fm_test_fold "$home/state/rsm.status"
  [ "$FM_TEST_FOLD" = "$blocker_row" ] \
    || fail "the keyed resend closed metric-name once delivered, and only the request's own blocker stays open, unchanged: $FM_TEST_FOLD"
  assert_contains "$(drain_out "$home")" "[key=$LOST_KEY]" "the request's own blocker stays the library's to close"

  dir="$TMP_ROOT/remote-resend-none"; mkdir -p "$dir"
  rhome=$(setup_remote_secondmate_home remote-resend-none)
  home=$(setup_remote_parent_home remote-resend-none "$rhome")
  printf 'needs-decision [key=metric-name]: which name for the metric\n' > "$home/state/rsm.status"
  lost_remote_request "$fb" "$home" "$ssh_log" "$dir" rsm --answers-none "status of the weekly run"
  case "$LOST_RESEND" in
    *" rsm --answers-none -- status\ of\ the\ weekly\ run") : ;;
    *) fail "a none-send must be printed with its one --answers-none, then -- and the message: $LOST_RESEND" ;;
  esac
  # The whole open-decision set before the none resend (metric-name and the request's own
  # reserved blocker); a none-send closes nothing, so the set after must be identical.
  # A none-send also appends no status line, so the status log itself must be unchanged
  # byte for byte: a close followed by a reopen of the blocker would leave the same fold.
  local open_before status_before="$dir/status.before"
  fm_test_fold "$home/state/rsm.status"
  open_before=$FM_TEST_FOLD
  cp "$home/state/rsm.status" "$status_before" || fail "setup: could not copy the status log"
  case "$open_before" in
    "metric-name"$'\t'"needs-decision"$'\t'"which name for the metric"$'\n'"$LOST_KEY"$'\t'"blocked"$'\t'?*) : ;;
    *) fail "setup: before the none resend, metric-name and $LOST_KEY must both be open: $open_before" ;;
  esac
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/none" || rc=$?
  expect_code 0 "$rc" "the printed none resend is accepted: $(cat "$dir/none.err")"
  assert_one_remote_record_body "$rhome" "$LOST_CORR" "status of the weekly run" "the printed none resend"
  cmp -s "$status_before" "$home/state/rsm.status" \
    || fail "the none resend appended to the status log: $(diff "$status_before" "$home/state/rsm.status")"
  fm_test_fold "$home/state/rsm.status"
  [ "$FM_TEST_FOLD" = "$open_before" ] \
    || fail "the none resend must leave the whole open set unchanged (metric-name and the reserved blocker): before: $open_before; after: $FM_TEST_FOLD"
  pass "fm-send remote: the printed resend repeats the original choice, keyed or none"
}

# The printed resend puts every option first, then a lone --, then the original message
# words (Main 1866 G2), so a message that holds --resolve-key, or that starts with a word
# like --answers-none after --, is re-delivered as the same message.
test_remote_printed_resend_keeps_the_message_boundary() {
  local dir fb ssh_log home rhome rc
  dir="$TMP_ROOT/remote-resend-boundary"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-resend-boundary)
  home=$(setup_remote_parent_home remote-resend-boundary "$rhome")
  printf 'working: watching the remote domain\n' > "$home/state/rsm.status"
  lost_remote_request "$fb" "$home" "$ssh_log" "$dir" rsm -- Please inspect --resolve-key example
  case "$LOST_RESEND" in
    *" rsm --answers-none -- Please inspect --resolve-key example") : ;;
    *) fail "the message words must follow a lone -- in the printed resend: $LOST_RESEND" ;;
  esac
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/inner" || rc=$?
  expect_code 0 "$rc" "the printed resend of a message holding --resolve-key is accepted: $(cat "$dir/inner.err")"
  assert_one_remote_record_body "$rhome" "$LOST_CORR" "Please inspect --resolve-key example" "the printed resend of a message holding --resolve-key"

  dir="$TMP_ROOT/remote-resend-boundary-dash"; mkdir -p "$dir"
  rhome=$(setup_remote_secondmate_home remote-resend-boundary-dash)
  home=$(setup_remote_parent_home remote-resend-boundary-dash "$rhome")
  printf 'working: watching the remote domain\n' > "$home/state/rsm.status"
  lost_remote_request "$fb" "$home" "$ssh_log" "$dir" rsm -- --answers-none rollout notes
  case "$LOST_RESEND" in
    *" rsm --answers-none -- --answers-none rollout notes") : ;;
    *) fail "a message after -- must stay after the one -- in the printed resend: $LOST_RESEND" ;;
  esac
  rc=0; run_printed_resend "$fb" "$ssh_log" "$LOST_RESEND" "$dir/dash" || rc=$?
  expect_code 0 "$rc" "the printed resend of a message that starts with --answers-none is accepted: $(cat "$dir/dash.err")"
  assert_one_remote_record_body "$rhome" "$LOST_CORR" "--answers-none rollout notes" "the printed resend of a message that starts with --answers-none"
  pass "fm-send remote: the printed resend keeps the message after a lone --, so option-like message words stay message"
}

test_remote_retry_failure_preserves_ambiguous_expectation() {
  local dir fb ssh_log home rhome rc err pend
  dir="$TMP_ROOT/remote-ambiguous-then-fail"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-ambiguous-then-fail)
  home=$(setup_remote_parent_home remote-ambiguous-then-fail "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_AFTER_AMBIGUOUS_RC=1 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a failed retry after unknown completion must not claim delivery"
  assert_contains "$err" "first transport attempt had unknown completion" \
    "the final error must retain the first attempt's ambiguous completion"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "an ambiguous first attempt must preserve its expectation when the retry fails"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the ambiguous expectation must remain delivery_unknown after a failed retry: $(cat "$pend")"
  [ "$(remote_inbox_records "$rhome" | grep -c . || true)" = 1 ] \
    || fail "the first attempt's durable record must remain the sole remote record"
  pass "fm-send remote: a failed retry cannot erase an earlier ambiguous delivery"
}

test_remote_fire_and_forget_never_arms_reply_recovery() {
  local dir fb ssh_log home rhome rc count delivery action
  dir="$TMP_ROOT/remote-fire-and-forget"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-fire-and-forget)
  home=$(setup_remote_parent_home remote-fire-and-forget "$rhome")
  delivery=0123456789abcdef

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_AFTER_AMBIGUOUS_RC=1 \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/out" 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "an ambiguous fire-and-forget delivery must report unconfirmed"
  [ "$(find "$home/state/pending-replies" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')" = 0 ] \
    || fail "fire-and-forget delivery created a pending-reply expectation"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the ambiguous fire-and-forget delivery did not land exactly once"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    fm_task_inbox_due_action "$rhome/state/parent-route" rsm)
  [ "$action" = quiet ] || fail "the remote fire-and-forget record armed inbox escalation: $action"

  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/retry.out" 2>"$dir/retry.err" \
    || fail "the fire-and-forget retry failed"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the same fire-and-forget delivery id created a duplicate remote record"
  grep -F "delivery=$delivery" "$(remote_inbox_records "$rhome" | head -1)" >/dev/null \
    || fail "the remote record omitted its fire-and-forget delivery identity"
  pass "fm-send remote: fire-and-forget delivery is idempotent without reply recovery"
}

test_remote_send_revalidates_after_retirement_lock() {
  local dir rhome meta lock ready release rc sender_pid holder_pid
  dir="$TMP_ROOT/remote-retire-race"; mkdir -p "$dir"
  rhome=$(setup_remote_secondmate_home remote-retire-race)
  meta="$rhome/state/parent-route/rsm.meta"
  lock="$rhome/state/parent-route/.meta-rsm.lock"
  ready="$dir/lock-ready"
  release="$dir/release-lock"
  FM_STATE_OVERRIDE="$rhome/state/parent-route" bash -c '
    . "$1"
    fm_task_inbox_lock_acquire "$2" || exit 91
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    rm -f "$5"
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$lock" "$ready" "$release" "$meta" &
  holder_pid=$!
  while [ ! -e "$ready" ]; do kill -0 "$holder_pid" 2>/dev/null || fail "metadata-lock holder exited early"; sleep 0.05; done

  rc=0
  env FM_HOME="$rhome" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-remote-secondmate-control.sh" send rsm "retirement-race steer" \
    >"$dir/out" 2>"$dir/err" &
  sender_pid=$!
  sleep 0.2
  : > "$release"
  wait "$sender_pid" || rc=$?
  wait "$holder_pid" || fail "metadata-lock holder failed"
  [ "$rc" -ne 0 ] || fail "a send must not enqueue after endpoint retirement won the metadata lock"
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a send re-created an orphan inbox after endpoint retirement"
  pass "remote control: send revalidates endpoint ownership under the metadata lock"
}

test_remote_send_revalidates_parent_route_after_retirement_lock() {
  local dir fb ssh_log home rhome meta lock ready release rc sender_pid holder_pid
  dir="$TMP_ROOT/remote-parent-retire-race"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-parent-retire-race)
  home=$(setup_remote_parent_home remote-parent-retire-race "$rhome")
  meta="$home/state/rsm.meta"
  lock="$home/state/.meta-rsm.lock"
  ready="$dir/lock-ready"
  release="$dir/release-lock"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_task_inbox_lock_acquire "$2" || exit 91
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    rm -f "$5"
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$lock" "$ready" "$release" "$meta" &
  holder_pid=$!
  while [ ! -e "$ready" ]; do kill -0 "$holder_pid" 2>/dev/null || fail "parent metadata-lock holder exited early"; sleep 0.05; done

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "parent-retirement-race steer" >"$dir/out" 2>"$dir/err" &
  sender_pid=$!
  sleep 0.2
  : > "$release"
  wait "$sender_pid" || rc=$?
  wait "$holder_pid" || fail "parent metadata-lock holder failed"
  [ "$rc" -ne 0 ] || fail "a remote send must not enqueue after parent retirement won the metadata lock"
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a remote send enqueued after its parent route retired"
  [ -z "$(pending_record "$home")" ] \
    || fail "a parent-route retirement failure left a created pending expectation"
  pass "fm-send remote: enqueue revalidates the parent route under its metadata lock"
}

test_remote_expected_host_revalidates_final_route() {
  local dir fb ssh_log home rhome rc err count
  dir="$TMP_ROOT/remote-expected-host"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-expected-host)
  home=$(setup_remote_parent_home remote-expected-host "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    FM_SEND_EXPECTED_SPAWN_GEN="" FM_SEND_EXPECTED_REMOTE_HOST=remote-mac \
    "$SEND" rsm --fire-and-forget 1111111111111111 "matching expected host" \
    >"$dir/match.out" 2>"$dir/match.err" || rc=$?
  expect_code 0 "$rc" "a matching expected remote host must allow delivery"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "a matching expected remote host did not deliver exactly once"

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    FM_SEND_EXPECTED_SPAWN_GEN="" FM_SEND_EXPECTED_REMOTE_HOST=retired-mac \
    "$SEND" rsm --fire-and-forget 2222222222222222 "stale expected host" \
    >"$dir/mismatch.out" 2>"$dir/mismatch.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "a mismatched expected remote host reported delivery"
  err=$(cat "$dir/mismatch.err")
  assert_contains "$err" "retired or changed route" \
    "a mismatched expected remote host did not report the route replacement: $err"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "a mismatched expected remote host reached the remote inbox"
  pass "fm-send remote: expected host is enforced by final route validation"
}

test_remote_resolve_key_closes_at_enqueue() {
  local dir fb ssh_log home rhome rc out
  dir="$TMP_ROOT/remote-key"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-key)
  home=$(setup_remote_parent_home remote-key "$rhome")
  printf 'needs-decision [key=upgrade-window]: tonight or the weekend\n' > "$home/state/rsm.status"

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --resolve-key upgrade-window "the weekend, freeze Friday" >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a durably recorded remote answer must exit 0"
  sed -E 's/ \[at=[0-9]+\]//' "$home/state/rsm.status" | grep -qF 'resolved [key=upgrade-window]: answered: the weekend, freeze Friday' \
    || fail "a recorded remote answer must close the decision at enqueue: $(cat "$home/state/rsm.status")"
  fm_test_fold "$home/state/rsm.status"
  if [ -n "$FM_TEST_FOLD" ]; then
    fail "the answered decision still lists as open after a recorded remote answer: $FM_TEST_FOLD"
  fi
  grep -rqF 'the weekend, freeze Friday' "$rhome/state/parent-route/rsm.inbox" \
    || fail "the remote answer must land in the remote steering inbox"
  pass "fm-send remote: a --resolve-key answer closes its decision at enqueue"
}

test_remote_slash_rides_inbox() {
  local dir fb ssh_log home rhome rc recs
  dir="$TMP_ROOT/remote-slash"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-slash)
  home=$(setup_remote_parent_home remote-slash "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "/audit the ledger" >/dev/null 2>"$dir/err" || rc=$?
  expect_code 0 "$rc" "a remote harness-native steer must ride the inbox and exit 0"
  recs=$(remote_inbox_records "$rhome")
  [ -n "$recs" ] || fail "a remote '/' steer must land in the remote steering inbox, not a typed plane"
  grep -rqF '/audit the ledger' "$rhome/state/parent-route/rsm.inbox" \
    || fail "the remote record must carry the harness-native text verbatim"
  pass "fm-send remote: every remote text, harness-native included, rides the inbox"
}

test_remote_real_failure_still_fails() {
  local dir fb ssh_log home rhome rc err
  dir="$TMP_ROOT/remote-fail"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-fail)
  home=$(setup_remote_parent_home remote-fail "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=1 \
    FM_FAKE_SSH_STDERR='error: remote secondmate rsm endpoint metadata is invalid; refusing access until it is explicitly migrated' \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a genuinely failed remote send must exit nonzero"
  assert_contains "$err" "steer not sent to remote secondmate rsm" \
    "a real remote failure must still report a real error"
  assert_contains "$err" "endpoint metadata is invalid" \
    "a real remote failure must surface the remote leg's own stderr"
  [ -z "$(pending_record "$home")" ] \
    || fail "a failed send must discard its undelivered expectation"
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a refused remote leg must leave no inbox record"
  pass "fm-send remote: a real remote failure still fails loudly with the remote diagnostics"
}

test_remote_exit3_no_longer_delivered() {
  local dir fb ssh_log home rhome rc err
  dir="$TMP_ROOT/remote-exit3"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-exit3)
  home=$(setup_remote_parent_home remote-exit3 "$rhome")

  # The typed-plane remote transport remapped a leg exit 3 to "delivered with
  # confirmation pending". That transport is deleted: any nonzero remote leg
  # status is a failure, never a delivery claim.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=3 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a nonzero remote leg must no longer be remapped to delivered"
  assert_not_contains "$err" "delivered to remote secondmate" \
    "the deleted exit-3-as-delivered remap must be gone"
  assert_contains "$err" "steer not sent to remote secondmate rsm" \
    "a failed remote leg must report the steer as not sent"
  [ -z "$(pending_record "$home")" ] \
    || fail "a failed remote leg must discard its undelivered expectation"
  pass "fm-send remote: exit 3 from the remote leg is a failure, never a delivery claim"
}

test_remote_transport_loss_preserves_expectation() {
  local dir fb ssh_log home rhome rc err pend
  dir="$TMP_ROOT/remote-255"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-255)
  home=$(setup_remote_parent_home remote-255 "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=255 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "an unknown-completion transport loss must exit nonzero"
  [ "$(cat "$ssh_log.count")" = 2 ] \
    || fail "fm-send must retry the identical remote leg once on ssh 255, got $(cat "$ssh_log.count") attempts"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "transport loss must print the supported safe resend boundary"
  assert_not_contains "$err" "do not resend" \
    "the deleted do-not-resend trap must be gone for transport loss"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "transport loss must preserve the expectation for reconciliation"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "transport loss must move the expectation to delivery_unknown: $(cat "$pend")"
  pass "fm-send remote: ssh 255 fails with resend-safe guidance and preserves the expectation"
}

test_remote_send_budget_bounds_busy_lane() {
  local dir fb ssh_log home rhome rc err count pend delivery corr ssh_before
  dir="$TMP_ROOT/remote-budget"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-budget)
  home=$(setup_remote_parent_home remote-budget "$rhome")
  delivery=aaaabbbbccccdddd

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_SEND_REMOTE_BUDGET=invalid \
    "$SEND" rsm --key Enter >"$dir/key-invalid.out" 2>"$dir/key-invalid.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid remote key budget must fail"
  assert_contains "$(cat "$dir/key-invalid.err")" "must be a positive integer" \
    "an invalid remote key budget must explain its validation failure"
  [ ! -f "$ssh_log.count" ] || fail "an invalid remote key budget reached the transport"

  # The lane hangs, then fails with ssh 255, which an unbounded send would retry:
  # one transport attempt, not elapsed time, proves the budget ended the wait.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=25 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm --key Enter >"$dir/key.out" 2>"$dir/key.err" || rc=$?
  expect_code 1 "$rc" "a bounded remote key must preserve the existing failure contract"
  assert_contains "$(cat "$dir/key.err")" "completion may be unknown" \
    "a bounded remote key failure must preserve its existing diagnostic"
  [ "$(cat "$ssh_log.count")" = 1 ] \
    || fail "a bounded remote key must make exactly one transport attempt"
  printf '0\n' > "$ssh_log.count"

  # T5: a fire-and-forget send to a mate behind a busy lane returns its
  # unconfirmed result within its own budget instead of waiting the lane out.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=25 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  expect_code 3 "$rc" "a budget-bounded fire-and-forget send must report unconfirmed: $err"
  assert_contains "$err" "delivery-id=$delivery" \
    "the bounded unconfirmed result must name the reusable delivery id"
  [ "$(cat "$ssh_log.count")" = 1 ] \
    || fail "a budget hit must not retry into the same busy lane, got $(cat "$ssh_log.count") attempts"

  # A retry with the same delivery id against the recovered lane dedups onto
  # the same remote record.
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/retry.out" 2>"$dir/retry.err" \
    || fail "the same-delivery-id retry after the budget hit failed"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "the same-delivery-id retry did not dedup onto one record, found $count"

  # A reply-bearing send names the budget and prints the correlation-reusing
  # resend command, with the expectation preserved as delivery-unknown.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=25 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm "please rename the metric" >"$dir/reply.out" 2>"$dir/reply.err" || rc=$?
  err=$(cat "$dir/reply.err")
  [ "$rc" -ne 0 ] || fail "a budget-bounded reply-bearing send must not claim confirmed delivery"
  assert_contains "$err" "within its 2s budget" \
    "the budget-bounded failure must name the budget that bounded it"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "the budget-bounded failure must print the supported safe resend boundary"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "a budget-bounded reply-bearing send must preserve its expectation"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the preserved expectation must record unknown delivery: $(cat "$pend")"

  # Invalid transport configuration fails before a correlation-reusing resend
  # mutates the preserved expectation or reaches the transport.
  corr=$(fm_pending_reply_get "$pend" corr_id)
  cp "$pend" "$dir/pending-before-invalid-budget"
  ssh_before=$(cat "$ssh_log.count")
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_SEND_REMOTE_BUDGET=invalid \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "please rename the metric" >"$dir/invalid.out" 2>"$dir/invalid.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid remote budget must fail the resend"
  assert_contains "$(cat "$dir/invalid.err")" "must be a positive integer" \
    "an invalid remote budget must explain its validation failure"
  [ "$(cat "$ssh_log.count")" = "$ssh_before" ] \
    || fail "an invalid remote budget reached the remote transport"
  cmp -s "$dir/pending-before-invalid-budget" "$pend" \
    || fail "an invalid remote budget mutated the reusable pending expectation: $(cat "$pend")"
  pass "fm-send remote: the remote leg is budget-bounded and stays idempotent across the bound"
}

test_local_secondmate_pending_keeps_expectation_armed() {
  local dir fb log home rc rec corr
  dir="$TMP_ROOT/local-pending-expectation"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-pending-expectation)
  fm_write_meta "$home/state/lsm.meta" \
    "window=sess:fm-lsm" "harness=claude" "kind=secondmate" "mode=secondmate" "home=$home/sm"

  # A harness-native slash invocation keeps the typed plane for a LOCAL marked
  # secondmate target, so this pins the kept armed-expectation semantics there.
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_PENDING=1 \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lsm "/audit the ledger" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "an unconfirmed local secondmate submit must exit delivered-unconfirmed"
  rec=$(pending_record "$home")
  [ -n "$rec" ] \
    || fail "the pending-reply expectation must survive an unconfirmed local secondmate send"
  [ "$(fm_pending_reply_get "$rec" phase)" = awaiting_report ] \
    || fail "the surviving expectation must stay armed, got $(fm_pending_reply_get "$rec" phase)"
  # Armed means resolvable: the mate's correlated report still closes it.
  corr=$(fm_pending_reply_get "$rec" corr_id)
  printf 'done [corr=%s]: ledger clean\n' "$corr" > "$home/state/lsm.status"
  fm_pending_reply_try_resolve "$home/state" "$corr" \
    || fail "a correlated report must still resolve the preserved expectation"
  pass "fm-send local: an unconfirmed secondmate send keeps its reply expectation armed"
}

test_local_secondmate_unknown_draft_preserves_delivery() {
  local dir fb log home rc rec corr expected
  dir="$TMP_ROOT/local-unknown-draft"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-unknown-draft)
  fm_write_meta "$home/state/lsm.meta" \
    "window=sess:fm-lsm" "harness=omp" "kind=secondmate" "mode=secondmate" "home=$home/sm"
  printf 'blocked [key=ledger]: need an audit\n' > "$home/state/lsm.status"
  cp "$home/state/lsm.status" "$dir/status-before"
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_UNKNOWN_DRAFT=1 FM_FAKE_TMUX_COMMAND=omp \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lsm --resolve-key ledger "/audit the ledger" >"$dir/out" 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "post-submit draft risk must report delivered-unconfirmed"
  assert_contains "$(cat "$dir/err")" "verdict=unknown-draft" \
    "the unconfirmed report must preserve the actual draft-risk verdict"
  assert_contains "$(cat "$dir/err")" "do not retype or blindly resend" \
    "post-submit draft risk must warn against duplicating the delivery"
  [ "$(cat "$log.types")" = literal ] || fail "draft risk must not retype the payload"
  [ "$(cat "$log.keys")" = Enter ] || fail "draft risk must stop after the first Enter"
  cmp -s "$dir/status-before" "$home/state/lsm.status" \
    || fail "an unconfirmed draft-risk delivery must leave the decision open"
  rec=$(pending_record "$home")
  [ -n "$rec" ] || fail "post-submit draft risk discarded the reply expectation"
  [ "$(fm_pending_reply_get "$rec" phase)" = awaiting_report ] \
    || fail "the draft-risk expectation must remain armed"
  [ -z "$(fm_pending_reply_get "$rec" delivered_epoch)" ] \
    || fail "draft risk must not claim confirmed delivery"
  corr=$(fm_pending_reply_get "$rec" corr_id)
  fm_pending_reply_embed_corr "${FM_FROMFIRST_MARK}/audit the ledger" "$corr" expected
  [ "$(cat "$log")" = "$expected" ] || fail "the typed request must match its reply correlation"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_UNKNOWN_DRAFT=1 FM_FAKE_TMUX_COMMAND=omp \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" lsm --resolve-key ledger "/audit the ledger" >"$dir/retry.out" 2>"$dir/retry.err" || rc=$?
  expect_code 1 "$rc" "an unresolved draft-risk delivery must refuse a blind resend"
  assert_contains "$(cat "$dir/retry.err")" "refusing to resend correlation $corr" \
    "the preserved delivery marker must prevent duplicate typing"
  [ "$(cat "$log.types")" = literal ] || fail "the refused resend typed again"
  [ "$(cat "$log.keys")" = Enter ] || fail "the refused resend pressed Enter again"
  printf 'done [corr=%s]: ledger clean\n' "$corr" >> "$home/state/lsm.status"
  fm_pending_reply_try_resolve "$home/state" "$corr" \
    || fail "a correlated report must resolve the preserved draft-risk expectation"
  pass "fm-send local: post-submit draft risk retains reply tracking without resending or closing decisions"
}

# Review N1: a local typed request whose submit stayed unconfirmed, then the
# real pending-reply escalation opens its reserved blocker. A no-choice resend
# with that correlation states no choice, so the ordinary choice rule refuses
# it (no exception for the correlation), before the lease guard and the later
# duplicate-resend guard run: the stale lease stays, nothing is typed again.
test_local_typed_resend_with_correlation_meets_the_choice_rule() {
  local dir fb log home rc rec corr key lease_before
  dir="$TMP_ROOT/local-typed-resend"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-typed-resend)
  fm_write_meta "$home/state/lsm.meta" \
    "window=sess:fm-lsm" "harness=omp" "kind=secondmate" "mode=secondmate" "home=$home/sm"
  printf 'working: auditing\n' > "$home/state/lsm.status"
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_UNKNOWN_DRAFT=1 FM_FAKE_TMUX_COMMAND=omp \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lsm "/audit the ledger" >"$dir/out" 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "setup: the typed request's submit stays unconfirmed: $(cat "$dir/err")"
  rec=$(pending_record "$home"); corr=$(fm_pending_reply_get "$rec" corr_id); key=pending-reply-$corr
  fm_pending_reply_mark_delivery_unknown "$home/state" "$corr" || true
  # shellcheck disable=SC2016 # the child bash expands its positional arguments
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
    bash -c '. "$1/bin/fm-pending-reply-lib.sh"; fm_pending_reply_maybe_escalate "$2" "$3"' _ "$ROOT" "$home/state" "$corr" \
    >/dev/null 2>&1 || true
  assert_contains "$(drain_out "$home")" "[key=$key]" "setup: the real escalation opens $key: $(cat "$home/state/lsm.status")"
  printf 'branch\t999999\t1\n' > "$home/state/.lease-lsm"
  lease_before=$(cksum < "$home/state/.lease-lsm")
  cp "$log" "$dir/log-before"; cp "$log.types" "$dir/types-before" 2>/dev/null || : > "$dir/types-before"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_UNKNOWN_DRAFT=1 FM_FAKE_TMUX_COMMAND=omp \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" lsm "/audit the ledger" >"$dir/retry.out" 2>"$dir/retry.err" || rc=$?
  expect_code 1 "$rc" "a no-choice resend with the correlation must refuse"
  assert_contains "$(cat "$dir/retry.err")" "states no choice" "the refusal is the choice rule, not a later guard: $(cat "$dir/retry.err")"
  assert_contains "$(cat "$dir/retry.err")" "[key=$key] blocked" "the refusal lists the request's own blocker"
  [ -e "$home/state/.lease-lsm" ] || fail "the refused resend removed the stale lease (the lease guard ran before the choice rule)"
  assert_equals "$lease_before" "$(cksum < "$home/state/.lease-lsm")" "the stale lease is unchanged"
  cmp -s "$dir/types-before" "$log.types" 2>/dev/null || [ ! -e "$log.types" ] || fail "the refused resend typed again"
  pass "fm-send local: a no-choice typed resend with its correlation meets the ordinary choice rule before the lease and duplicate guards"
}

test_local_pending_reports_delivered_unconfirmed() {
  local dir fb log home rc err
  dir="$TMP_ROOT/local-pending"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-pending)

  # An explicit backend target is the typed plane, so the exit-3 ladder still
  # governs it.
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_PENDING=1 \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" sess:win "steer text" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  expect_code 3 "$rc" "an unconfirmed local submit must exit with the delivered-unconfirmed status"
  assert_contains "$err" "submission is unconfirmed" \
    "the unconfirmed local submit must be described honestly"
  assert_not_contains "$err" "not submitted" \
    "an unconfirmed local submit must not claim the text was not submitted"
  assert_not_contains "$err" "error:" \
    "an unconfirmed local submit must not carry an error-styled report"
  pass "fm-send local: an unconfirmed submit exits 3 with an honest non-error report"
}

test_local_pending_does_not_close_resolve_key() {
  local dir fb log home rc out
  dir="$TMP_ROOT/local-pending-key"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-pending-key)
  fm_write_meta "$home/state/t2.meta" "window=sess:fm-t2" "kind=ship"
  printf 'blocked [key=creds]: need the deploy token\n' > "$home/state/t2.status"

  # A harness-native slash answer keeps the typed plane, so the unconfirmed
  # ladder still governs it; a plain-text answer would close at enqueue instead.
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_PENDING=1 \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" t2 --resolve-key creds "/vault fetch deploy-token" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "an unconfirmed local answer must exit with the delivered-unconfirmed status"
  if grep -F 'resolved' "$home/state/t2.status" >/dev/null; then
    fail "an unconfirmed local answer must not close the decision: $(cat "$home/state/t2.status")"
  fi
  out=$(drain_out "$home")
  printf '%s' "$out" | grep -F '[key=creds]' >/dev/null \
    || fail "the blocker must stay open after an unconfirmed local answer: $out"
  pass "fm-send local: an unconfirmed submit still never closes a --resolve-key decision"
}

test_remote_steer_lands_in_remote_inbox
test_remote_rerun_is_idempotent
test_remote_printed_resend_survives_real_escalation
test_remote_printed_resend_keeps_the_message_boundary
test_remote_printed_resend_carries_the_original_choice
test_remote_retry_failure_preserves_ambiguous_expectation
test_remote_fire_and_forget_never_arms_reply_recovery
test_remote_send_revalidates_after_retirement_lock
test_remote_send_revalidates_parent_route_after_retirement_lock
test_remote_expected_host_revalidates_final_route
test_remote_resolve_key_closes_at_enqueue
test_remote_slash_rides_inbox
test_remote_real_failure_still_fails
test_remote_exit3_no_longer_delivered
test_remote_transport_loss_preserves_expectation
test_remote_send_budget_bounds_busy_lane
test_local_typed_resend_with_correlation_meets_the_choice_rule
test_local_pending_reports_delivered_unconfirmed
test_local_pending_does_not_close_resolve_key
test_local_secondmate_pending_keeps_expectation_armed
test_local_secondmate_unknown_draft_preserves_delivery

echo "all fm-send-remote-delivery tests passed"
