#!/usr/bin/env bash
# DOD-16: the bot token and the signing secret never reach a tracked file or home runtime state.
# The plane runs with a known token and signing secret (mirror, poll, arm, check, a transport
# failure, the owner-request intake: arm, a poll, and a standing check that each take in
# a typed request, and the thread conversation: a follow-up typed in a request thread and
# Firstmate's answer posted into it, and the full-text read of them), its stdout and stderr are captured inside the scanned home, and the
# scan then looks for either secret anywhere in tracked files, state, data, and
# config. The scan prints paths and counts only; never a secret or contents.
set -euo pipefail
# Every plane run here is on a transcript; the real transport is closed so none can reach Slack.
export FM_SLACK_NO_NETWORK=1
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
command -v tasks-axi >/dev/null || { printf 'skip: tasks-axi not found\n'; exit 0; }
cd "$ROOT"
TMP=$(fm_test_tmproot fm-slack-secret-scan)
FIX="$ROOT/tests/fixtures/slack"
# The token holds an ampersand so that a request can deliver it as an entity the presentation decodes.
SECRET=${FM_SLACK_TEST_SECRET:-"fixture&secret-$(date +%s)-$$"}
SIGNING=${FM_SLACK_TEST_SIGNING:-"fixture-signing-$(date +%s)-$$"}
HELPER="$ROOT/tests/fm_slack_watch_test.py"
planted="$ROOT/tests/.fm-slack-secret-planted"
cleanup() { rm -f "$planted"; }
trap cleanup EXIT HUP INT TERM
HOMES=("$TMP/ok" "$TMP/failing" "$TMP/intake" "$TMP/second")
bash "$FIX/make-home.sh" mirror "${HOMES[0]}" >/dev/null
bash "$FIX/make-home.sh" unreachable "${HOMES[1]}" >/dev/null
bash "$FIX/make-home.sh" intake "${HOMES[2]}" >/dev/null
bash "$FIX/make-home.sh" intake "${HOMES[3]}" >/dev/null

run_plane() {  # <home> <capture-name> <command> [args...]
  local h=$1 name=$2
  shift 2
  mkdir -p "$h/data/captured"
  FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" FM_CONFIG_OVERRIDE="$h/config" \
    SLACK_BOT_TOKEN="$SECRET" SLACK_SIGNING_SECRET="$SIGNING" "$@" > "$h/data/captured/$name.out" 2> "$h/data/captured/$name.err" || true
}

run_plane "${HOMES[0]}" mirror "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
run_plane "${HOMES[0]}" poll "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json"
run_plane "${HOMES[0]}" arm "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json"
run_plane "${HOMES[0]}" check "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/mirror/transcript.json"
run_plane "${HOMES[1]}" poll "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/unreachable/transcript.json"

# The owner-request intake: arm, then two typed requests, one taken in by a poll and one by the standing check.
INTAKE="$FIX/intake/transcript.json"
run_plane "${HOMES[2]}" arm "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE"
replay=$(python3 "$HELPER" replay-file "${HOMES[2]}/state/slack-watch")
python3 "$HELPER" owner-message "$replay" 2000.000100 U0TESTOWNER 'a request typed while the plane is armed'
run_plane "${HOMES[2]}" request-poll "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
python3 "$HELPER" owner-message "$replay" 2000.000200 U0TESTOWNER 'a second request, taken in by the standing check'
run_plane "${HOMES[2]}" request-check "$ROOT/bin/fm-slack-check.sh" check --replay "$INTAKE"

# Requests that hold the plane's own values: the token, the signing secret, and the token as an entity that the
# presentation decodes. Slack keeps what the owner typed (the replay state stands in for Slack and is not scanned);
# the plane's state, outputs and records must hold the marker instead.
joined=$(python3 -c 'import sys; print(sys.argv[1].replace("&", "&amp;"))' "$SECRET")
python3 "$HELPER" owner-message "$replay" 2000.000300 U0TESTOWNER "a request that holds $SECRET"
python3 "$HELPER" owner-message "$replay" 2000.000400 U0TESTOWNER "a request that holds $SIGNING"
python3 "$HELPER" owner-message "$replay" 2000.000500 U0TESTOWNER "a request whose entity joins it: $joined"
run_plane "${HOMES[2]}" request-secrets "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
for ts in 2000.000300 2000.000400 2000.000500; do
  grep -q "^check: slack request $ts .*secret removed" "${HOMES[2]}/data/captured/request-secrets.out" || fail "the request $ts did not carry the marker and its flag"
done

# The second person's requests: their own DM window, with the same values in their text (the token, the signing secret, and the token as an entity).
SECOND="$FIX/second-person/transcript.json"
run_second() { FM_SLACK_SECOND_USER=U0SYNTHSEC1 run_plane "$@"; }
run_second "${HOMES[3]}" arm "$ROOT/bin/fm-slack-check.sh" arm --replay "$SECOND"
run_second "${HOMES[3]}" start-poll "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND"
second_replay=$(python3 "$HELPER" replay-file "${HOMES[3]}/state/slack-watch")
python3 "$HELPER" owner-message "$second_replay" 3000.000100 U0SYNTHSEC1 "second person request that holds $SECRET" '{"channel": "D0SECONDDM1"}'
python3 "$HELPER" owner-message "$second_replay" 3000.000200 U0SYNTHSEC1 "second person request that holds $SIGNING" '{"channel": "D0SECONDDM1"}'
python3 "$HELPER" owner-message "$second_replay" 3000.000300 U0SYNTHSEC1 "second person request whose entity joins it: $joined" '{"channel": "D0SECONDDM1"}'
run_second "${HOMES[3]}" request-secrets "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND"
for ts in 3000.000100 3000.000200 3000.000300; do
  grep -q "^check: slack request $ts from U0SYNTHSEC1: .*secret removed" "${HOMES[3]}/data/captured/request-secrets.out" || fail "the second person request $ts did not carry the marker and its flag"
done
[ "$(grep -c '"method": "chat.postMessage"' "${HOMES[3]}/state/slack-watch/outbound.jsonl")" = 3 ] || fail "the second person requests were not all acknowledged"
# Their records are kept in their own store, second-requests.jsonl (the owner's requests.jsonl holds nothing of theirs); the full scan below reads it.
[ -s "${HOMES[3]}/state/slack-watch/second-requests.jsonl" ] || fail "the second person requests left no record to scan"

# The scan is only meaningful if the plane really ran with the token.
[ -s "${HOMES[0]}/state/slack-watch/state.json" ] || fail "the plane left no state to scan"
[ -s "${HOMES[0]}/state/slack-watch/outbound.jsonl" ] || fail "the mirror posted nothing"
grep -q '^armed: ' "${HOMES[0]}/data/captured/arm.out" || fail "the arm did not run"
grep -q 'transport failure' "${HOMES[1]}/data/captured/poll.out" || fail "the failure path did not run"
grep -q '^check: slack request 2000.000100 ' "${HOMES[2]}/data/captured/request-poll.out" || fail "the intake poll did not take the request in"
grep -q '^check: slack request 2000.000200 ' "${HOMES[2]}/data/captured/request-check.out" || fail "the intake check did not take the request in"
[ "$(grep -c '"method": "chat.postMessage"' "${HOMES[2]}/state/slack-watch/outbound.jsonl")" = 5 ] || fail "the intake did not acknowledge all five requests"

# The thread conversation: the owner replies inside the first request's thread, a poll wakes it as a follow-up,
# and Firstmate's answer goes into the same thread through the reply command.
python3 "$HELPER" reply "$replay" 2000.000100 2000.000300 U0TESTOWNER 'a follow-up typed in the first request thread'
run_plane "${HOMES[2]}" followup-poll "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
printf '%s' 'an answer for the first request' \
  | run_plane "${HOMES[2]}" reply "$ROOT/bin/fm-slack-reply.sh" --thread 2000.000100 --to 2000.000300 --replay "$INTAKE"
grep -q '^check: slack follow-up 2000.000300 to request 2000.000100 ' "${HOMES[2]}/data/captured/followup-poll.out" || fail "the poll did not take the follow-up in"
# A follow-up that holds the plane's own values, and an answer that Firstmate writes with them: the follow-up line carries the marker and its flag,
# and the answer is refused before anything is sent (a value never leaves in a post).
python3 "$HELPER" reply "$replay" 2000.000100 2000.000400 U0TESTOWNER "a follow-up that holds $SECRET and $SIGNING"
run_plane "${HOMES[2]}" followup-secrets "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
grep -q '^check: slack follow-up 2000.000400 to request 2000.000100 .*secret removed' "${HOMES[2]}/data/captured/followup-secrets.out" || fail "the follow-up did not carry the marker and its flag"
printf '%s' "an answer that holds $SECRET" | run_plane "${HOMES[2]}" reply-secret "$ROOT/bin/fm-slack-reply.sh" --thread 2000.000100 --to 2000.000400 --replay "$INTAKE"
grep -q '^slack: refused: secret_collides_with_marker' "${HOMES[2]}/data/captured/reply-secret.err" || fail "an answer that holds the token was not refused"
grep -q '^replied: ' "${HOMES[2]}/data/captured/reply.out" || fail "the reply command did not post the answer"
[ "$(grep -c '"method": "chat.postMessage"' "${HOMES[2]}/state/slack-watch/outbound.jsonl")" = 6 ] || fail "the thread conversation did not add exactly the one answer (five acknowledgements and the answer)"

# The full-text read: the requests that hold the plane's own values, and the follow-up that holds both, read in full; each value shows as the marker.
run_plane "${HOMES[2]}" read-request-token "$ROOT/bin/fm-slack-read.sh" --thread 2000.000300 --replay "$INTAKE"
run_plane "${HOMES[2]}" read-request-signing "$ROOT/bin/fm-slack-read.sh" --thread 2000.000400 --replay "$INTAKE"
run_plane "${HOMES[2]}" read-request-entity "$ROOT/bin/fm-slack-read.sh" --thread 2000.000500 --replay "$INTAKE"
run_plane "${HOMES[2]}" read-followup "$ROOT/bin/fm-slack-read.sh" --thread 2000.000100 --message 2000.000400 --replay "$INTAKE"
for name in read-request-token:2000.000300:2000.000300 read-request-signing:2000.000400:2000.000400 read-request-entity:2000.000500:2000.000500 \
    read-followup:2000.000400:2000.000100; do
  IFS=: read -r capture message request <<<"$name"
  grep -q "^slack message $message in request $request from U0TESTOWNER: " < <(head -n 1 "${HOMES[2]}/data/captured/$capture.out") \
    || fail "the read $capture did not print the message"
  grep -qF '[secret removed]' < <(tail -n 1 "${HOMES[2]}/data/captured/$capture.out") || fail "the read $capture did not carry the marker"
done
[ "$(tail -n 1 "${HOMES[2]}/data/captured/read-followup.out" | grep -oF '[secret removed]' | wc -l | tr -d ' ')" = 2 ] \
  || fail "the follow-up read did not replace both values"

# The replay's stand-ins for Slack that this test created, by provenance: each (home, transcript) pair a run of the plane used. The replay keeps its stand-in at
# one exact path that the pair decides (bin/fm_slack_replay.py: <home>/state/slack-watch/replay-state-<the first 16 hex of sha256(resolved transcript path)>.json);
# only those exact paths are set aside, never a file for its name or its content (F11 of the reviews of c5868b6f and 5048f815).
STANDINS=$(printf '%s\t%s\n' \
  "${HOMES[0]}" "$FIX/mirror/transcript.json" "${HOMES[0]}" "$FIX/arming/arm.json" "${HOMES[1]}" "$FIX/unreachable/transcript.json" \
  "${HOMES[2]}" "$INTAKE" "${HOMES[3]}" "$SECOND")

scan() {  # <output-file>; prints matches=N
  FM_SLACK_SCAN_SECRET="$SECRET" FM_SLACK_SCAN_SIGNING="$SIGNING" FM_SLACK_SCAN_STANDINS="$STANDINS" python3 - "$1" "${HOMES[@]}" <<'PY'
import hashlib, os, subprocess, sys
out, homes = sys.argv[1], sys.argv[2:]
needles = [os.environ['FM_SLACK_SCAN_SECRET'].encode(), os.environ['FM_SLACK_SCAN_SIGNING'].encode()]
standins = set()
for pair in os.environ['FM_SLACK_SCAN_STANDINS'].split('\n'):
    if pair:
        home, transcript = pair.split('\t')
        digest = hashlib.sha256(os.path.realpath(transcript).encode()).hexdigest()[:16]
        standins.add(os.path.realpath(os.path.join(home, 'state', 'slack-watch', 'replay-state-' + digest + '.json')))
paths = subprocess.check_output(['git', 'ls-files', '-z']).split(b'\0')
paths += [os.path.join(root, name).encode()
          for home in homes
          for part in ('state', 'data', 'config')
          for root, _, names in os.walk(os.path.join(home, part))
          for name in names]
matches = []
for raw in paths:
    if not raw:
        continue
    path = raw.decode(errors='replace')
    if not os.path.isfile(path):
        continue
    data = open(path, 'rb').read()
    # Only the replay's own stand-ins for Slack are set aside, by their exact provenance paths above (they keep what the people typed into the stand-in DMs).
    # Every other tracked or state file is scanned, whatever its name or content.
    if os.path.realpath(path) not in standins and any(needle in data for needle in needles):
        matches.append(path)
with open(out, 'w') as handle:
    for path in matches:
        handle.write('match: ' + path + '\n')
print('matches=' + str(len(matches)))
PY
}
scan "$TMP/clean.out" > "$TMP/clean.count"
[ "$(cat "$TMP/clean.count")" = "matches=0" ] || fail "the token reached a tracked file or home state"

# Planted state copy, inside a longer line.
printf '{"token": "%s"}\n' "$SECRET" > "${HOMES[0]}/state/leak.txt"
scan "$TMP/state.out" > "$TMP/state.count"
[ "$(cat "$TMP/state.count")" = "matches=1" ] || fail "the scan missed a planted state copy"
grep -q "match: ${HOMES[0]}/state/leak.txt" "$TMP/state.out" || fail "the state match was not named"

# Planted copies that carry the replay's schema bytes or its file name but are not a stand-in this test created: each is scanned and found.
rm -f "${HOMES[0]}/state/leak.txt"
cp "${HOMES[3]}/state/slack-watch/second-requests.jsonl" "$TMP/second-requests.kept"
printf '{"schema": "fm-slack-replay-state.v1", "value": "%s"}\n' "$SECRET" > "${HOMES[3]}/state/slack-watch/second-requests.jsonl"
printf '{"schema": "fm-slack-replay-state.v1", "value": "%s"}\n' "$SECRET" > "${HOMES[0]}/state/slack-watch/replay-state-0000000000000000.json"
scan "$TMP/spoof.out" > "$TMP/spoof.count"
[ "$(cat "$TMP/spoof.count")" = "matches=2" ] || fail "the scan set aside a file for its schema bytes or its name"
grep -q "match: ${HOMES[3]}/state/slack-watch/second-requests.jsonl" "$TMP/spoof.out" || fail "a schema-bearing second-person store was set aside"
grep -q "match: ${HOMES[0]}/state/slack-watch/replay-state-0000000000000000.json" "$TMP/spoof.out" || fail "a replay-named file outside the provenance list was set aside"
rm -f "${HOMES[0]}/state/slack-watch/replay-state-0000000000000000.json"
mv "$TMP/second-requests.kept" "${HOMES[3]}/state/slack-watch/second-requests.jsonl"

# Planted tracked copy, using a temporary index so the real index is untouched.
export GIT_INDEX_FILE="$TMP/index"
git read-tree HEAD
printf '%s\n' "$SECRET" > "$planted"
git add -f tests/.fm-slack-secret-planted
scan "$TMP/tracked.out" > "$TMP/tracked.count"
cleanup
unset GIT_INDEX_FILE
[ "$(cat "$TMP/tracked.count")" = "matches=1" ] || fail "the scan missed a planted tracked copy"
grep -q 'tests/.fm-slack-secret-planted' "$TMP/tracked.out" || fail "the tracked match was not named"
[ "$(grep -c "$SECRET" "$TMP/tracked.out" || true)" = 0 ] || fail "the scan printed the literal secret"
printf 'ok - scan redacted and detected both planted copies\n'
