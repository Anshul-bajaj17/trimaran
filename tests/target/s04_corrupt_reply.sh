#!/bin/sh
# S4 (PLAN.md 7.2): one replica corrupts a single reply.
# Passes when the client sees 0 wrong answers and the proxy identifies the
# replica that lied and takes it out. With a stateless service it is also
# restarted (part 4, added in stage 3).
#
# Part 1: once for each slot, with the three answers arriving in whatever
#         order they happen to.
# Part 2: the order is forced so the corrupt answer is one of the first two.
#         The first two then differ and both replicas become SUSPECT; the
#         third answer clears the honest one and condemns the other.
# Part 3: the order is forced so the corrupt answer comes last, after the
#         other two have already decided the vote.
# Part 4: a stateless service (MIX) behind a proxy run with -r stateless:
#         the replica that lied is replaced and the group is TRIPLEX again.
# Part 5: added in stage 4. The service with its state (ADD) behind a proxy
#         run with its defaults: the replica that lied is replaced by one
#         that is given the state of the two others.
# Parts 1 to 3 are from stage 2 and run with -r off: the replica stays out.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
AT=500
kill_leftovers
for SLOT in 0 1 2; do
    echo "== S4: the replica in slot $SLOT corrupts its reply to request $AT =="
    start_proxy s04.proxy.$SLOT.log -r off -- -f ".r$SLOT.:corrupt:$AT" || finish S4
    ./counter_client $SERVICE $N >s04.client.$SLOT.log 2>&1
    CLIENT_RC=$?
    stop_proxy
    grep -v '^progress' s04.client.$SLOT.log
    proxy_events

    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s04.client.$SLOT.log $N
    expect_states $(states_with_down $SLOT)
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_mismatch 1
    expect_stat detect_timeout 0
    expect_stat detect_crash 0
    expect_stat no_majority 0
done

echo "== S4: slot 1 corrupts request $AT and slot 2 answers it late: slots 0 and 1 are the first two =="
start_proxy s04.proxy.suspect.log -r off -- -f ".r1.:corrupt:$AT" -f ".r2.:pause:$AT:30" || finish S4
./counter_client $SERVICE $N >s04.client.suspect.log 2>&1
CLIENT_RC=$?
stop_proxy
grep -v '^progress' s04.client.suspect.log
proxy_events
check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s04.client.suspect.log $N
expect_states HEALTHY DOWN HEALTHY
expect_stat suspects 2
expect_stat detect_mismatch 1
expect_stat faults_masked 1
expect_stat no_majority 0
check "slots 0 and 1 were both SUSPECT" \
    sh -c "grep -q '^tmr_proxy: suspect: slot=0 ' $PLOG && grep -q '^tmr_proxy: suspect: slot=1 ' $PLOG"
check "the third answer cleared slot 0, the honest one" grep -q '^tmr_proxy: cleared: slot=0 ' "$PLOG"

echo "== S4: slot 1 corrupts request $AT and answers it late: the vote is already decided =="
start_proxy s04.proxy.late.log -r off -- -f ".r1.:pause:$AT:30" -f ".r1.:corrupt:$AT" || finish S4
./counter_client $SERVICE $N >s04.client.late.log 2>&1
CLIENT_RC=$?
stop_proxy
grep -v '^progress' s04.client.late.log
proxy_events
check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s04.client.late.log $N
expect_states HEALTHY DOWN HEALTHY
expect_stat suspects 0
expect_stat detect_mismatch 1
expect_stat faults_masked 1

# Extension of stage 3: with a stateless service (MIX, -r stateless) the replica that lied is restarted.
# The fault is planted in generation 1 only, so generation 2 is an honest replica.
# liar_is_replaced <tag> <client option or ""> <resyncs expected> [proxy options...]
liar_is_replaced() {
    X=$1
    COPT=$2
    RESYNCS=$3
    shift 3
    start_proxy s04.proxy.$X.log "$@" -- -f ".r1.g1:corrupt:$AT" || finish S4
    LIAR=$(dstat replica.1.pid)
    ./counter_client $COPT $SERVICE $N >s04.client.$X.log 2>&1
    CLIENT_RC=$?
    wait_until 50 dstat_is mode TRIPLEX
    grep -v '^progress' s04.client.$X.log
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s04.client.$X.log $N
    expect_dstat mode TRIPLEX
    expect_replica 0 HEALTHY 1
    expect_replica 1 HEALTHY 2
    expect_replica 2 HEALTHY 1
    expect_dstat faults_detected 1
    expect_dstat faults_masked 1
    expect_dstat detect_mismatch 1
    expect_dstat detect_timeout 0
    expect_dstat detect_crash 0
    expect_dstat restarts 1
    expect_dstat no_majority 0
    expect_svc_count 3 "three counter_svc processes are running"
    expect_dstat resyncs_completed "$RESYNCS"
    expect_dstat resyncs_aborted 0
    if [ "$RESYNCS" -gt 0 ]; then
        expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s04.client.$X.log)"
    fi
    cat "$STATUS" >s04.status.$X.txt
    stop_proxy
    proxy_events
    expect_snapshot_is_stats s04.status.$X.txt
    check "the replica that lied was killed by the proxy (pid $LIAR ended by signal 9)" \
        grep -q "^tmr_proxy: replica slot=1 pid=$LIAR ended by signal 9\$" "$PLOG"
}

echo "== S4 extended: stateless service, generation 1 of slot 1 corrupts its reply to request $AT; it must be replaced =="
liar_is_replaced x -x 0 -r stateless
echo "== S4 extended: service with state, proxy defaults, generation 1 of slot 1 corrupts its reply to request $AT; it must be replaced by a replica with the state =="
liar_is_replaced r "" 1
finish S4
