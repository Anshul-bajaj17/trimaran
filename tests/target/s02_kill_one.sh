#!/bin/sh
# S2 (PLAN.md 7.2): kill one replica mid-stream, once for each slot.
#
# Parts 1 and 2, from stage 2. The service is used with state (ADD) and the
# proxy runs with -r off: a replica that is taken out stays out, and the two
# others go on.
#   1  Passes when the client sees 0 wrong and 0 errors and the proxy
#      reports one fault, masked, found as a crash.
#   2  A replica killed while no request is in flight at all must be noticed
#      without one; the proxy logs it as kind=died.
#
# Parts 3 and 4, the extension of stage 3. The service is used without state
# (MIX) and the proxy runs with -r stateless.
#   3  Once for each slot: the killed replica comes back as generation 2 and
#      the group returns to TRIPLEX. What the status device says is compared
#      with the test's own counts: the requests it sent, the one fault it
#      caused, the one restart, and that after the restart all three
#      replicas answer every request again.
#   4  The same for a replica killed while no request is in flight.
#
# Parts 5 and 6, the extension of stage 4. The service is used with its
# state (ADD) and the proxy runs with its defaults (-r resync).
#   5  As part 3: the killed replica comes back as generation 2, this time
#      with the state of the two others copied into it. In addition the
#      total each of the three replicas holds, read from the replica itself,
#      must be the total the clients were given.
#   6  A replica killed while no request is in flight, after 100 requests.
#      The new replica gets no request before it is asked: the total it
#      holds can only have come from the copy.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
KILL_AT=500
kill_leftovers
for SLOT in 0 1 2; do
    echo "== S2: SIGKILL of the replica in slot $SLOT while a client runs =="
    start_proxy s02.proxy.$SLOT.log -r off || finish S2
    ./counter_client -w 1000 $SERVICE $N >s02.client.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q "^progress $KILL_AT\$" s02.client.$SLOT.log || bad "client did not reach request $KILL_AT"
    VICTIM=$(replica_pid $SLOT)
    kill -KILL "$VICTIM"
    AT_KILL=$(last_progress s02.client.$SLOT.log)
    echo "-- sent SIGKILL to pid $VICTIM; the client's last line then: '$AT_KILL' --"
    wait $CLIENT
    CLIENT_RC=$?
    stop_proxy
    grep -v '^progress' s02.client.$SLOT.log
    proxy_events

    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s02.client.$SLOT.log $N
    check "the replica was killed while the client was running (at '$AT_KILL' of $N)" \
        [ -n "$AT_KILL" -a "$AT_KILL" != "progress $N" ]
    expect_states $(states_with_down $SLOT)
    expect_stat mode DUPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_crash 1
    expect_stat no_majority 0
    expect_stat refused 0
done

echo "== S2: SIGKILL of a replica while no request is in flight; no request is sent afterwards =="
start_proxy s02.proxy.idle.log -r off || finish S2
VICTIM=$(replica_pid 1)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.1.state DOWN
stop_proxy
proxy_events
check "the proxy noticed the death with no request to tell it (kind=died)" \
    grep -q '^tmr_proxy: fault: slot=1 .* kind=died ' "$PLOG"
expect_states HEALTHY DOWN HEALTHY
expect_stat mode DUPLEX
expect_stat received 0
expect_stat detect_crash 1
expect_stat restarts 0

AFTER=300

# comes_back <tag> <slot> <client option or ""> <resyncs expected> [proxy options...]
# The replica in <slot> is killed while a client runs, and must come back.
comes_back() {
    X=$1
    SLOT=$2
    COPT=$3
    RESYNCS=$4
    shift 4
    start_proxy s02.proxy.$X$SLOT.log "$@" || finish S2
    ./counter_client $COPT -w 1000 $SERVICE $N >s02.client.$X$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q "^progress $KILL_AT\$" s02.client.$X$SLOT.log || bad "client did not reach request $KILL_AT"
    VICTIM=$(dstat replica.$SLOT.pid)
    kill -KILL "$VICTIM"
    AT_KILL=$(last_progress s02.client.$X$SLOT.log)
    echo "-- sent SIGKILL to pid $VICTIM (slot $SLOT, from the status device); the client's last line then: '$AT_KILL' --"
    wait $CLIENT
    CLIENT_RC=$?
    wait_until 50 dstat_is mode TRIPLEX
    grep -v '^progress' s02.client.$X$SLOT.log
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s02.client.$X$SLOT.log $N
    check "the replica was killed while the client was running (at '$AT_KILL' of $N)" \
        [ -n "$AT_KILL" -a "$AT_KILL" != "progress $N" ]

    echo "-- the group after the restart, from the status device --"
    grep -E '^(mode|replica\.[0-9]\.(state|gen|pid|name))=' "$STATUS" | tr '\n' ' '
    echo
    expect_dstat mode TRIPLEX
    for S in 0 1 2; do
        if [ "$S" -eq "$SLOT" ]; then
            expect_replica "$S" HEALTHY 2
        else
            expect_replica "$S" HEALTHY 1
        fi
    done
    NEWPID=$(dstat replica.$SLOT.pid)
    check "slot $SLOT has a new process (pid $NEWPID, was $VICTIM)" [ -n "$NEWPID" -a "$NEWPID" != "$VICTIM" -a "$NEWPID" != 0 ]
    check "pid $NEWPID is a running counter_svc registered as $SERVICE.r$SLOT.g2" \
        sh -c "pidin -p $NEWPID -F '%A' | grep -q 'counter_svc.* $SERVICE.r$SLOT.g2 *\$'"
    expect_svc_count 3 "three counter_svc processes are running"

    # The test's own counts. The client sent one GET, one request with an unknown op, and N requests.
    SENT=$((N + 2))
    expect_dstat received $SENT
    expect_dstat voted $SENT
    expect_dstat sequenced $SENT
    expect_dstat faults_detected 1
    expect_dstat faults_masked 1
    expect_dstat detect_crash 1
    expect_dstat restarts 1
    expect_dstat starts 4
    expect_dstat starts_failed 0
    expect_dstat no_majority 0
    expect_dstat refused 0

    # After the restart all three must take part again: a second client, and each slot's count of
    # requests for which it gave the decided answer must rise by exactly what that client sent.
    A0=$(dstat replica.0.agreed); A1=$(dstat replica.1.agreed); A2=$(dstat replica.2.agreed)
    ./counter_client $COPT $SERVICE $AFTER >s02.client.$X$SLOT.after.log 2>&1
    AFTER_RC=$?
    grep -v '^progress' s02.client.$X$SLOT.after.log
    check "second client exit status 0" [ "$AFTER_RC" -eq 0 ]
    expect_client s02.client.$X$SLOT.after.log $AFTER
    B0=$(dstat replica.0.agreed); B1=$(dstat replica.1.agreed); B2=$(dstat replica.2.agreed)
    check "after the restart every replica gave the decided answer to all $((AFTER + 2)) requests of a second client (slots 0 1 2: +$((B0 - A0)) +$((B1 - A1)) +$((B2 - A2)))" \
        [ "$((B0 - A0))" -eq "$((AFTER + 2))" -a "$((B1 - A1))" -eq "$((AFTER + 2))" -a "$((B2 - A2))" -eq "$((AFTER + 2))" ]
    expect_dstat received $((SENT + AFTER + 2))
    expect_dstat faults_detected 1
    expect_dstat mode TRIPLEX
    expect_dstat resyncs_completed "$RESYNCS"
    expect_dstat resyncs_aborted 0
    if [ "$RESYNCS" -gt 0 ]; then
        # The state went with it: every replica holds the total the second client was given last.
        expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s02.client.$X$SLOT.after.log)"
    fi

    # The log may still hold lines of proxies that have ended; this proxy's lines carry its pid.
    echo "-- this proxy's event log, from slog2info -b tmr_proxy (fault events have code 1) --"
    slog2info -b tmr_proxy 2>&1 | grep " tmr_proxy\.$PROXY " >s02.slog.$X$SLOT.log
    grep -E " (fault|starting: slot=$SLOT gen=2|replica slot=$SLOT gen=)" s02.slog.$X$SLOT.log | sed "s/  */ /g"
    check "slog2: the fault is logged with its sequence number, slot, generation and kind" \
        grep -Eq " 1 +fault: slot=$SLOT gen=1 pid=$VICTIM kind=[a-z_()A-Z ]+ seq=[0-9]+ " s02.slog.$X$SLOT.log
    check "slog2: the new generation is logged as HEALTHY" \
        grep -q "replica slot=$SLOT gen=2 pid=$NEWPID name=$SERVICE.r$SLOT.g2 state=HEALTHY" s02.slog.$X$SLOT.log

    cat "$STATUS" >s02.status.$X$SLOT.txt
    stop_proxy
    proxy_events
    expect_snapshot_is_stats s02.status.$X$SLOT.txt
    check "the fault was masked while the group was in DUPLEX" \
        grep -q "^tmr_proxy: fault: slot=$SLOT gen=1 pid=$VICTIM .* masked=yes mode=DUPLEX\$" "$PLOG"
    check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
}

for S2SLOT in 0 1 2; do
    echo "== S2 extended: stateless service, SIGKILL of the replica in slot $S2SLOT while a client runs; it must come back =="
    comes_back x $S2SLOT -x 0 -r stateless
done

echo "== S2 extended: stateless service, SIGKILL of a replica while no request is in flight; it must come back =="
start_proxy s02.proxy.xidle.log -r stateless || finish S2
VICTIM=$(dstat replica.1.pid)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.1.gen 2
wait_until 50 dstat_is mode TRIPLEX
expect_dstat mode TRIPLEX
expect_replica 0 HEALTHY 1
expect_replica 1 HEALTHY 2
expect_replica 2 HEALTHY 1
expect_dstat received 0
expect_dstat faults_detected 1
expect_dstat detect_crash 1
expect_dstat restarts 1
expect_svc_count 3 "three counter_svc processes are running"
./counter_client -x $SERVICE $AFTER >s02.client.xidle.log 2>&1
AFTER_RC=$?
grep -v '^progress' s02.client.xidle.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s02.client.xidle.log $AFTER
expect_dstat replica.1.agreed $((AFTER + 2))
cat "$STATUS" >s02.status.xidle.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s02.status.xidle.txt
check "the proxy noticed the death with no request to tell it (kind=died)" \
    grep -q '^tmr_proxy: fault: slot=1 .* kind=died ' "$PLOG"

for S2SLOT in 0 1 2; do
    echo "== S2 extended: service with state, proxy defaults, SIGKILL of the replica in slot $S2SLOT while a client runs; it must come back with the state =="
    comes_back r $S2SLOT "" 1
done

echo "== S2 extended: service with state, SIGKILL of a replica while no request is in flight; it must come back with the state =="
start_proxy s02.proxy.ridle.log || finish S2
./counter_client $SERVICE 100 >s02.client.ridle.pre.log 2>&1
expect_client s02.client.ridle.pre.log 100
T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
VICTIM=$(dstat replica.1.pid)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.1.gen 2
wait_until 50 dstat_is mode TRIPLEX
expect_dstat mode TRIPLEX
expect_replica 0 HEALTHY 1
expect_replica 1 HEALTHY 2
expect_replica 2 HEALTHY 1
expect_dstat received 103
expect_dstat faults_detected 1
expect_dstat detect_crash 1
expect_dstat restarts 1
expect_dstat resyncs_completed 1
expect_svc_count 3 "three counter_svc processes are running"
T1=$(replica_total 1)
check "the new replica holds the total of the two others, $T, before any request has reached it (it holds $T1)" \
    [ -n "$T" -a "$T1" = "$T" ]
A1=$(dstat replica.1.agreed)
./counter_client $SERVICE $AFTER >s02.client.ridle.log 2>&1
AFTER_RC=$?
grep -v '^progress' s02.client.ridle.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s02.client.ridle.log $AFTER
expect_dstat replica.1.agreed $((A1 + AFTER + 2))
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s02.client.ridle.log)"
cat "$STATUS" >s02.status.ridle.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s02.status.ridle.txt
expect_log "the resync was completed" "^tmr_proxy: resync completed: slot=1 gen=2 bytes=8 .*state=HEALTHY mode=TRIPLEX\$"
finish S2
