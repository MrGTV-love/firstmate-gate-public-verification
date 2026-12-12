#!/usr/bin/env bash
# Behavior tests for the parked supervision host: its arm-identity refresh and
# its wait between probes of the arm.
# shellcheck disable=SC2016 # fixture scripts expand in their own shells
set -u

# shellcheck source=tests/fm-supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-supervision-host-helpers.sh"

# A parked host refreshes its arm's recorded identity until the arm's status
# line is out, and then no more. Each refresh runs an awk over the host record
# with the identity it read (-v id=...); the rewrite that can follow also sets
# OFS and is not counted. The fake counts the refreshes of the whole run, to show
# it sees one at all, and those the host made as their parent after the probe
# file names it.
test_parked_host_stops_refreshing_a_settled_arm_identity() {
  local home host_pid real_awk refreshes
  home=$(make_home park-refresh attended)
  real_awk=$(command -v awk)
  cat > "$home/fakebin/awk" <<SH
#!/bin/bash
pid=''
case " \$* " in
  *' -v OFS='*) ;;
  *' -v id='*'.supervision-host '*)
    echo x >> "\$FM_HOME/refreshes-seen"
    if [ -f "\$FM_HOME/probe-host" ]; then
      IFS= read -r pid < "\$FM_HOME/probe-host" || true
      [ "\$PPID" != "\$pid" ] || echo x >> "\$FM_HOME/park-refreshes"
    fi
    ;;
esac
exec "$real_awk" "\$@"
SH
  chmod +x "$home/fakebin/awk"
  start_host "$home"
  wait_until 150 watcher_live "$home" || fail "park-refresh: no watcher started"
  wait_until 150 grep -q '^watcher: ' "$home/host.out" || fail "park-refresh: the host never printed the arm's status line"
  host_pid=$("$real_awk" -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
  [ -n "$host_pid" ] || fail "park-refresh: no recorded host"
  printf '%s\n' "$host_pid" > "$home/probe-host"
  # Six one-second passes of the park: the old loop refreshed on each of them.
  sleep 6
  kill -0 "$host_pid" 2>/dev/null || fail "park-refresh: the host ended during the park"
  [ -s "$home/refreshes-seen" ] \
    || fail "park-refresh: the counter saw no identity refresh at all, so it proves nothing"
  refreshes=$(wc -l < "$home/park-refreshes" 2>/dev/null | tr -d ' ')
  refreshes=${refreshes:-0}
  [ "$refreshes" -le 1 ] \
    || fail "park-refresh: a parked host refreshed its settled arm identity $refreshes times in 6 s; at most 1 is left after the status line"
  stop_home_processes "$home"
  pass "host: a parked host refreshed its settled arm identity $refreshes times in 6 s (at most 1)"
}

# A parked host waits between its probes of the arm without starting a process.
# The fake sleep counts the sleeps the host itself starts once the probe file
# names it; the old loop started two a second.
test_parked_host_waits_without_starting_sleep() {
  local home host_pid real_sleep sleeps
  home=$(make_home park-nap attended)
  real_sleep=$(command -v sleep)
  cat > "$home/fakebin/sleep" <<SH
#!/bin/bash
pid=''
echo x >> "\$FM_HOME/sleeps-seen"
if [ -f "\$FM_HOME/probe-host" ]; then
  IFS= read -r pid < "\$FM_HOME/probe-host" || true
  [ "\$PPID" != "\$pid" ] || echo x >> "\$FM_HOME/park-sleeps"
fi
exec "$real_sleep" "\$@"
SH
  chmod +x "$home/fakebin/sleep"
  start_host "$home"
  wait_until 150 watcher_live "$home" || fail "park-nap: no watcher started"
  wait_until 150 grep -q '^watcher: ' "$home/host.out" || fail "park-nap: the host never printed the arm's status line"
  host_pid=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
  [ -n "$host_pid" ] || fail "park-nap: no recorded host"
  printf '%s\n' "$host_pid" > "$home/probe-host"
  sleep 6
  kill -0 "$host_pid" 2>/dev/null || fail "park-nap: the host ended during the park"
  [ -s "$home/sleeps-seen" ] \
    || fail "park-nap: the counter saw no sleep at all, so it proves nothing"
  sleeps=0
  [ ! -f "$home/park-sleeps" ] || sleeps=$(wc -l < "$home/park-sleeps" | tr -d ' ')
  [ "$sleeps" -eq 0 ] \
    || fail "park-nap: a parked host started sleep $sleeps times in 6 s; the wait between probes must start none"
  stop_home_processes "$home"
  pass "host: a parked host started sleep $sleeps times in 6 s"
}

# fm_nap_half: the timed read waits, reports the half seconds it took, and a
# descriptor that went bad turns the nap back into the sleep it replaced
# instead of a loop that never waits.
test_nap_half_waits_and_falls_back() {
  local out
  out=$(bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    fm_nap_open "$2" || { echo "open failed"; exit 0; }
    start=$SECONDS; total=0
    while [ "$total" -lt 8 ]; do fm_nap_half; total=$((total + FM_NAP_HALVES)); done
    took=$((SECONDS - start))
    [ "$took" -ge 3 ] && [ "$took" -le 6 ] || { echo "eight half seconds took ${took}s"; exit 0; }
    [ -n "$FM_NAP_FD" ] || { echo "a good descriptor was dropped"; exit 0; }
    eval "exec $FM_NAP_FD<&-"
    start=$SECONDS
    fm_nap_half; fm_nap_half; fm_nap_half; fm_nap_half
    took=$((SECONDS - start))
    [ -z "$FM_NAP_FD" ] || { echo "a bad descriptor was kept"; exit 0; }
    [ "$took" -ge 1 ] || { echo "four naps on a bad descriptor did not wait"; exit 0; }
    echo ok
  ' _ "$ROOT" "$TMP_ROOT" 2>&1)
  [ "$out" = ok ] || fail "nap: $out"
  pass "host: fm_nap_half waits by a timed read and falls back to sleep on a bad descriptor"
}

run_host_case test_parked_host_stops_refreshing_a_settled_arm_identity
run_host_case test_parked_host_waits_without_starting_sleep
run_host_case test_nap_half_waits_and_falls_back
