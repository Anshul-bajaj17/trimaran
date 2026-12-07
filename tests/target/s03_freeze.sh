#!/bin/sh
# S3 (PLAN.md 7.2): freeze one replica with SIGSTOP, once for each slot.
# The frozen replica answers nothing and does not die, so only the request
# deadline can find it. Passes when the client sees 0 wrong and 0 errors, the
# proxy records the fault as a timeout, and the frozen process has been killed.
#
# Then two more ways to hang, planted inside the replica: asleep inside a
# request, and spinning inside a request.
# These parts are from stage 2 and run with -r off: the replica stays out.
#
# Extended in stage 3 for a service without state (MIX, -r stateless) and in
# stage 4 for the service with its state (ADD, the proxy's defaults): the
# replica the proxy killed comes back, in stage 4 with the state of the two
# others, and all three hold the total the client was given.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
AT=500
kill_leftovers
for SLOT in 0 1 2; do
    echo "== S3: SIGSTOP of the replica in slot $SLOT while a client runs =="
    start_proxy s03.proxy.$SLOT.log -r off || finish S3
    ./counter_client -w 1000 $SERVICE $N >s03.client.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q "^progress $AT\$" s03.client.$SLOT.log || bad "client did not reach request $AT"
    VICTIM=$(replica_pid $SLOT)
    kill -STOP "$VICTIM"
    AT_STOP=$(last_progress s03.client.$SLOT.log)
    echo "-- sent SIGSTOP to pid $VICTIM; the client's last line then: '$AT_STOP' --"
    wait $CLIENT
    CLIENT_RC=$?
    stop_proxy
    grep -v '^progress' s03.client.$SLOT.log
    proxy_events

    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s03.client.$SLOT.log $N
    check "the replica was frozen while the client was running (at '$AT_STOP' of $N)" \
        [ -n "$AT_STOP" -a "$AT_STOP" != "progress $N" ]
    expect_states $(states_with_down $SLOT)
    expect_stat mode DUPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_timeout 1
    expect_stat detect_crash 0
    expect_stat no_majority 0
    expect_stat refused 0
    check "the frozen replica was killed by the proxy (ended by signal 9)" \
        grep -q "^tmr_proxy: replica slot=$SLOT pid=$VICTIM ended by signal 9\$" "$PLOG"
done

for HANG in pause spin; do
    echo "== S3: the replica in slot 1 hangs inside request $AT ($HANG) =="
    start_proxy s03.proxy.$HANG.log -r off -- -f ".r1.:$HANG:$AT" || finish S3
    ./counter_client $SERVICE $N >s03.client.$HANG.log 2>&1
    CLIENT_RC=$?
    stop_proxy
    grep -v '^progress' s03.client.$HANG.log
    proxy_events

    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s03.client.$HANG.log $N
    expect_states HEALTHY DOWN HEALTHY
    expect_stat faults_masked 1
    expect_stat detect_timeout 1
    expect_stat detect_crash 0
done

# frozen_comes_back <tag> <client option or ""> <resyncs expected> [proxy options...]
frozen_comes_back() {
    X=$1
    COPT=$2
    RESYNCS=$3
    shift 3
    start_proxy s03.proxy.$X.log "$@" || finish S3
    ./counter_client $COPT -w 1000 $SERVICE $N >s03.client.$X.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q "^progress $AT\$" s03.client.$X.log || bad "client did not reach request $AT"
    VICTIM=$(dstat replica.1.pid)
    kill -STOP "$VICTIM"
    echo "-- sent SIGSTOP to pid $VICTIM; the client's last line then: '$(last_progress s03.client.$X.log)' --"
    wait $CLIENT
    CLIENT_RC=$?
    wait_until 50 dstat_is mode TRIPLEX
    grep -v '^progress' s03.client.$X.log
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s03.client.$X.log $N
    expect_dstat mode TRIPLEX
    expect_replica 1 HEALTHY 2
    expect_dstat faults_detected 1
    expect_dstat faults_masked 1
    expect_dstat detect_timeout 1
    expect_dstat detect_crash 0
    expect_dstat restarts 1
    expect_svc_count 3 "three counter_svc processes are running"
    expect_dstat resyncs_completed "$RESYNCS"
    expect_dstat resyncs_aborted 0
    if [ "$RESYNCS" -gt 0 ]; then
        expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s03.client.$X.log)"
    fi
    cat "$STATUS" >s03.status.$X.txt
    stop_proxy
    proxy_events
    expect_snapshot_is_stats s03.status.$X.txt
    check "the frozen replica was killed by the proxy (ended by signal 9)" \
        grep -q "^tmr_proxy: replica slot=1 pid=$VICTIM ended by signal 9\$" "$PLOG"
}

# hung_comes_back <tag> <client option or ""> <resyncs expected> [proxy options...]
hung_comes_back() {
    X=$1
    COPT=$2
    RESYNCS=$3
    shift 3
    start_proxy s03.proxy.${X}pause.log "$@" -- -f ".r1.g1:pause:$AT" || finish S3
    ./counter_client $COPT $SERVICE $N >s03.client.${X}pause.log 2>&1
    CLIENT_RC=$?
    wait_until 50 dstat_is mode TRIPLEX
    grep -v '^progress' s03.client.${X}pause.log
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s03.client.${X}pause.log $N
    expect_dstat mode TRIPLEX
    expect_replica 1 HEALTHY 2
    expect_dstat detect_timeout 1
    expect_dstat restarts 1
    expect_dstat faults_detected 1
    expect_dstat resyncs_completed "$RESYNCS"
    expect_dstat resyncs_aborted 0
    if [ "$RESYNCS" -gt 0 ]; then
        expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s03.client.${X}pause.log)"
    fi
    cat "$STATUS" >s03.status.${X}pause.txt
    stop_proxy
    proxy_events
    expect_snapshot_is_stats s03.status.${X}pause.txt
}

echo "== S3 extended: stateless service, SIGSTOP of the replica in slot 1; it must be killed and come back =="
frozen_comes_back x -x 0 -r stateless
echo "== S3 extended: stateless service, generation 1 of slot 1 hangs inside request $AT; generation 2 must take over =="
hung_comes_back x -x 0 -r stateless
echo "== S3 extended: service with state, proxy defaults, SIGSTOP of the replica in slot 1; it must be killed and come back with the state =="
frozen_comes_back r "" 1
echo "== S3 extended: service with state, generation 1 of slot 1 hangs inside request $AT; generation 2 must take over with the state =="
hung_comes_back r "" 1
finish S3
