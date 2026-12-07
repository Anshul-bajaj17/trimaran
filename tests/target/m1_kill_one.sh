#!/bin/sh
# Milestone M1 acceptance test (PLAN.md section 5). Runs on the QNX target,
# in the directory that holds tmr_proxy, counter_svc and counter_client.
# From the build host: make m1
#
# Part 1: three replicas of counter_svc behind tmr_proxy. A client sends
#         2000 requests; one replica is killed with SIGKILL when the client
#         has reported about 500. Passes when the client still got 2000
#         correct answers, no wrong one and no error, and the proxy reports
#         one replica DOWN and at least one masked fault. The proxy runs
#         with -r off, as it behaved when this milestone was reached: the
#         replica stays out. That it comes back is tested by S2.
# Part 2: the same client against one unprotected counter_svc that is killed
#         the same way. This must FAIL at the client; it shows that the test
#         can fail and that part 1 passed because of the proxy.
#
# Prints "M1 PASS" or "M1 FAIL". Exit status 0 on PASS.
# The client pauses between requests (M1_PAUSE_US) only so that the kill
# lands in the middle of the run. Nothing is timed.

cd "$(dirname "$0")" || exit 2
. ./limit.sh # a time limit, so that a stall is a failure and not a run that never ends

N=${M1_REQUESTS:-2000}
KILL_AT=${M1_KILL_AT:-500}
PAUSE_US=${M1_PAUSE_US:-1000}
SERVICE=counter
fail=0

ok()  { echo "  ok:   $*"; }
bad() { echo "  FAIL: $*"; fail=1; }

# wait_until <tenths of a second> <command...>: true as soon as the command succeeds
wait_until() {
    limit=$1
    shift
    i=0
    while [ "$i" -lt "$limit" ]; do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

show_processes() {
    echo "pid tid ppid name thread prio state blocked-on:"
    pidin -P tmr_proxy -F "%a %b %e %N %h %p %J %B" | sed 1d
    pidin -P counter_svc -F "%a %b %e %N %h %p %J %B" | sed 1d
    echo "pid and command line:"
    pidin -P tmr_proxy -F "%a %A" | sed 1d
    pidin -P counter_svc -F "%a %A" | sed 1d
}

last_progress() {
    grep '^progress' "$1" | tail -1
}

# Nothing may be left over from an earlier run.
slay -f -Q -s SIGKILL tmr_proxy counter_client counter_svc >/dev/null 2>&1
rm -f proxy.log client.log bare.log client_bare.log

echo "== system =="
uname -a

echo "== part 1: three replicas behind tmr_proxy, one killed mid-run =="
./tmr_proxy -r off $SERVICE ./counter_svc >proxy.log 2>&1 &
PROXY=$!
if ! wait_until 100 test -e /dev/name/local/$SERVICE; then
    bad "tmr_proxy did not attach the name $SERVICE"
    cat proxy.log
    kill -KILL $PROXY 2>/dev/null
    echo "M1 FAIL"
    exit 1
fi
echo "-- processes before the fault (pidin) --"
show_processes

./counter_client -w "$PAUSE_US" $SERVICE "$N" >client.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q "^progress $KILL_AT\$" client.log || bad "client did not reach request $KILL_AT"
VICTIM=$(sed -n 's/^tmr_proxy: replica slot=1 .*pid=\([0-9]*\) .*state=HEALTHY$/\1/p' proxy.log | head -1)
kill -KILL "$VICTIM"
AT_KILL=$(last_progress client.log)
echo "-- sent SIGKILL to the replica in slot 1 (pid $VICTIM); the client's last line then: '$AT_KILL' --"
wait $CLIENT
CLIENT_RC=$?

echo "-- processes after the client finished (pidin) --"
show_processes
kill -TERM $PROXY
wait $PROXY
PROXY_RC=$?

echo "-- client output (progress lines left out) --"
grep -v '^progress' client.log
echo "-- proxy output --"
cat proxy.log

echo "-- checks --"
STATS=$(grep '^tmr_proxy: stats ' proxy.log | tail -1)
MASKED=$(echo "$STATS" | sed -n 's/.* faults_masked=\([0-9]*\).*/\1/p')
DOWN=$(grep '^tmr_proxy: replica slot=' proxy.log | tail -3 | grep -c 'state=DOWN$')
HEALTHY=$(grep '^tmr_proxy: replica slot=' proxy.log | tail -3 | grep -c 'state=HEALTHY$')

[ "$CLIENT_RC" -eq 0 ] && ok "client exit status 0" || bad "client exit status $CLIENT_RC"
grep -q "^counter_client: requests=$N correct=$N wrong=0 errors=0\$" client.log \
    && ok "client: requests=$N correct=$N wrong=0 errors=0" \
    || bad "client did not report correct=$N wrong=0 errors=0"
[ "$AT_KILL" != "progress $N" ] && [ -n "$AT_KILL" ] \
    && ok "the replica was killed while the client was running (at '$AT_KILL' of $N)" \
    || bad "the kill did not land mid-run (client was at '$AT_KILL')"
[ "$DOWN" -eq 1 ] && [ "$HEALTHY" -eq 2 ] \
    && ok "proxy reports one replica DOWN and two HEALTHY" \
    || bad "proxy reports $DOWN DOWN and $HEALTHY HEALTHY, expected 1 and 2"
grep '^tmr_proxy: replica slot=1 ' proxy.log | tail -1 | grep -q 'state=DOWN$' \
    && ok "the DOWN replica is the one that was killed (slot 1)" \
    || bad "slot 1 is not reported DOWN"
[ -n "$MASKED" ] && [ "$MASKED" -ge 1 ] \
    && ok "proxy reports faults_masked=$MASKED" \
    || bad "proxy reports no masked fault"
echo "$STATS" | grep -q ' mode=DUPLEX .* no_majority=0 refused=0 ' \
    && ok "proxy ended in DUPLEX with no_majority=0 refused=0" \
    || bad "proxy statistics are not DUPLEX with no_majority=0 refused=0"
[ "$PROXY_RC" -eq 0 ] && ok "proxy exit status 0" || bad "proxy exit status $PROXY_RC"

echo "== part 2: the same client against one unprotected counter_svc, killed the same way =="
./counter_svc -B $SERVICE.bare >bare.log 2>&1 &
BARE=$!
wait_until 100 test -e /dev/name/local/$SERVICE.bare || bad "counter_svc did not attach its name"
./counter_client -w "$PAUSE_US" $SERVICE.bare "$N" >client_bare.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q "^progress $KILL_AT\$" client_bare.log || bad "client did not reach request $KILL_AT"
kill -KILL $BARE
AT_KILL=$(last_progress client_bare.log)
echo "-- sent SIGKILL to the service (pid $BARE); the client's last line then: '$AT_KILL' --"
wait $CLIENT
BARE_CLIENT_RC=$?
wait $BARE 2>/dev/null

echo "-- client output (progress lines left out) --"
grep -v '^progress' client_bare.log

echo "-- checks --"
ERRORS=$(sed -n 's/^counter_client: requests=.* errors=\([0-9]*\)$/\1/p' client_bare.log)
[ "$BARE_CLIENT_RC" -ne 0 ] && grep -q '^FAIL$' client_bare.log \
    && ok "without the proxy the client fails (exit status $BARE_CLIENT_RC)" \
    || bad "without the proxy the client did not fail"
[ -n "$ERRORS" ] && [ "$ERRORS" -ge 1 ] \
    && ok "without the proxy the client reports errors=$ERRORS" \
    || bad "without the proxy the client reported no errors"

slay -f -Q -s SIGKILL tmr_proxy counter_client counter_svc >/dev/null 2>&1

if [ "$fail" -eq 0 ]; then
    echo "M1 PASS"
else
    echo "M1 FAIL"
fi
exit "$fail"
