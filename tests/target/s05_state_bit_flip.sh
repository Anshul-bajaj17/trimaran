#!/bin/sh
# S5 (PLAN.md 7.2): one bit flips in the state one replica holds.
#
# Nothing crashes and nothing hangs: the replica goes on answering, from a
# total that is now wrong. Its next answer differs from the two others, the
# vote finds it, the proxy kills it, starts a new one and copies the state
# of the two others into it.
#
# The flip is made by SIGUSR2 to the replica (a test hook of counter_svc,
# which prints a line when it does it). Run once for each slot, each time
# under a paced client of 2,000 ADD requests, when it has reported request
# 500. A second client of 300 requests follows.
# Passes when, for each slot,
#   - both clients: every request correct, 0 wrong, 0 errors
#   - one fault, found by the vote as a mismatch, masked
#   - one resync, completed; the group is TRIPLEX again with generation 2
#   - during the second client every slot's count of agreed answers rises by
#     exactly the number of messages that client sent: 3-of-3 on each
#   - the total each replica holds, read from the replica itself, is the
#     total the clients were given
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
M=300
kill_leftovers
for SLOT in 0 1 2; do
    echo "== S5: a bit of the state flips in slot $SLOT =="
    start_proxy s05.proxy.$SLOT.log || finish S5
    ./counter_client -w 2000 $SERVICE $N >s05.client.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q '^progress 500$' s05.client.$SLOT.log || bad "the client did not reach request 500"
    VICTIM=$(dstat replica.$SLOT.pid)
    inject flip $SLOT
    wait $CLIENT
    CLIENT_RC=$?
    grep -v '^progress' s05.client.$SLOT.log
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s05.client.$SLOT.log $N
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
    expect_replica $SLOT HEALTHY 2
    check "the replica that held the wrong total (pid $VICTIM) is gone" sh -c "! kill -0 $VICTIM"

    A0=$(dstat replica.0.agreed)
    A1=$(dstat replica.1.agreed)
    A2=$(dstat replica.2.agreed)
    ./counter_client $SERVICE $M >s05.client2.$SLOT.log 2>&1
    expect_client s05.client2.$SLOT.log $M
    # The second client sent its GET, its request with an unknown op and M ADDs.
    for S in 0 1 2; do
        eval "BEFORE=\$A$S"
        AFTER=$(dstat replica.$S.agreed)
        check "slot $S agreed with every answer of the second client ($((AFTER - BEFORE)) of $((M + 2)))" \
            [ $((AFTER - BEFORE)) -eq $((M + 2)) ]
    done
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s05.client2.$SLOT.log)"
    stop_proxy
    proxy_events
    expect_log "the replica flipped the bit" "^counter_svc: counter.r$SLOT.g1 flipped a bit of its total\$"
    expect_log "the vote found it" "^tmr_proxy: fault: slot=$SLOT gen=1 .*kind=mismatch .*masked=yes"
    expect_log "the resync was completed" "^tmr_proxy: resync completed: slot=$SLOT gen=2 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_mismatch 1
    expect_stat detect_crash 0
    expect_stat detect_timeout 0
    expect_stat resyncs_started 1
    expect_stat resyncs_completed 1
    expect_stat resyncs_aborted 0
    expect_stat snapshot_mismatch 0
    expect_stat restarts 1
    expect_stat no_majority 0
    expect_stat refused 0
done
finish S5
