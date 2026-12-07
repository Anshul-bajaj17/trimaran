#!/bin/sh
# S10 (PLAN.md 7.2): several clients at different priorities at once.
# Passes when every client sees 0 wrong and 0 errors, and the service's
# final total equals the sum of everything the clients had acknowledged,
# so no request was lost or applied twice.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=5000
PRIOS="5 10 20 30"
echo "== S10: four clients at priorities $PRIOS, $N requests each, at the same time =="
kill_leftovers
start_proxy s10.proxy.log || finish S10
PIDS=
for P in $PRIOS; do
    ./counter_client -s -p $P $SERVICE $N >s10.client.$P.log 2>&1 &
    PIDS="$PIDS $!"
done
ALL_RC=0
for PID in $PIDS; do
    wait $PID || ALL_RC=1
done
TOTAL=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
stop_proxy

SUM=0
MIXED=0
for P in $PRIOS; do
    echo "-- client at priority $P --"
    grep -v '^progress' s10.client.$P.log
    expect_client s10.client.$P.log $N
    A=$(sed -n 's/^counter_client: acked_sum=\([0-9]*\) .*/\1/p' s10.client.$P.log)
    I=$(sed -n 's/^counter_client: .* interleaved=\([0-9]*\)$/\1/p' s10.client.$P.log)
    SUM=$((SUM + ${A:-0}))
    MIXED=$((MIXED + ${I:-0}))
done
proxy_events

check "every client exit status 0" [ "$ALL_RC" -eq 0 ]
check "the service's total ($TOTAL) equals the sum the clients had acknowledged ($SUM)" [ "$TOTAL" = "$SUM" ]
check "the clients really ran at the same time ($MIXED replies had another client's request in between)" \
    [ "$MIXED" -ge 1 ]
expect_stat faults_detected 0
expect_stat no_majority 0
expect_stat refused 0
expect_states HEALTHY HEALTHY HEALTHY
finish S10
