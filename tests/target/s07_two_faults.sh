#!/bin/sh
# S7 (PLAN.md 7.2): two replicas are lost. With the counter client, and since
# stage 5 with the lander simulation as well (parts 6 and 7).
#
# One replica cannot vote. The proxy must refuse every request from then on
# with EIO, report SAFE_STOP, and never pass on the answer of the one
# replica that is left.
#   part 1  two replicas killed by one kill command, between two requests of
#           a client (the client is held for the moment of the kill, so that
#           the count of what was applied is exact)
#   part 2  two replicas killed while a request is in flight: that request
#           has one answer, which is not a majority, and is refused
#   part 3  the same with a request that changes the state (ADD), to record
#           what a refusal means: the request was sent to all three before
#           two of them were lost, so the one that is left has applied it.
#           The client is told EIO, which says "no answer", not "not done";
#           the group is in SAFE_STOP and gives nobody an answer from that
#           replica
#   part 4  one replica killed, and a second one while the replacement of
#           the first is still starting (a test option makes it slow)
#   part 5  as part 1, for a service declared stateless (-r stateless, MIX)
#   part 6  the lander: two replicas of guidance_svc crash inside the same
#           request, tick 150
#   part 7  the lander, scene 4 of the demo with seed 1: a flipped bit in
#           slot 0 at tick 123, and at tick 126, while slot 0 is still being
#           replaced, a hang in slot 1
# Passes when, in each part,
#   - the client: 0 wrong; every request was either answered correctly or
#     refused with EIO; at least one of each
#   - the proxy: SAFE_STOP; it refused exactly the requests the client saw
#     fail, and a client that comes afterwards is refused as well
#   - parts 1 and 4: the total the remaining replica holds is the sum of the
#     requests that were answered: a request refused in SAFE_STOP was
#     applied nowhere. The replica that was being started is not left
#     running
#   - part 3: the remaining replica is exactly the one request ahead
#   - parts 6 and 7: the lander keeps ticking, sees no wrong answer, flies by
#     its backup law from the tick of the second fault and lands; the
#     requests it saw refused are exactly those the proxy refused or could
#     not decide
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000

# after_safe_stop <client log> <slot left> <the service has state: yes|no>
after_safe_stop() {
    grep -v '^progress' "$1"
    client_counts "$1"
    check "client: 0 wrong (requests=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" [ "$C_WRONG" -eq 0 ]
    check "client: every request was answered correctly or refused" [ $((C_CORRECT + C_ERRORS)) -eq "$C_SENT" ]
    check "client: some requests were answered and some refused" [ "$C_CORRECT" -gt 0 -a "$C_ERRORS" -gt 0 ]
    check "client: the refusal is EIO" grep -q 'failed: Input/output error$' "$1"
    expect_dstat mode SAFE_STOP
    expect_dstat refused "$C_ERRORS"
    check "a client that comes afterwards is refused with EIO" \
        sh -c "./counter_client -g $SERVICE 2>&1 | grep -q 'cannot read the total: Input/output error'"
    expect_dstat refused $((C_ERRORS + 1))
    expect_dstat "replica.$2.state" HEALTHY
    if [ "$3" = yes ]; then
        wait_until 50 svc_count_is 1
        check "one counter_svc process is left" svc_count_is 1
        as_t=$(replica_total "$2")
        check "the remaining replica holds what was acknowledged: total=$as_t acked_sum=$(client_acked "$1")" \
            [ "$as_t" = "$(client_acked "$1")" ]
    fi
    stop_proxy
    proxy_events
    expect_stat mode SAFE_STOP
    expect_stat faults_detected 2
    expect_stat faults_masked 1
    expect_stat no_majority 0
    expect_stat resyncs_completed 0
}

kill_leftovers
echo "== S7 part 1: two replicas killed at once =="
start_proxy s07.proxy.1.log || finish S7
./counter_client -w 2000 $SERVICE $N >s07.client.1.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 500$' s07.client.1.log || bad "the client did not reach request 500"
hold_client $CLIENT
kill -KILL "$(dstat replica.0.pid)" "$(dstat replica.1.pid)"
wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not go to SAFE_STOP (mode=$(dstat mode))"
release_client $CLIENT
wait $CLIENT
after_safe_stop s07.client.1.log 2 yes
expect_stat restarts 0

echo "== S7 part 2: two replicas killed while a request is in flight =="
start_proxy s07.proxy.2.log -d 10000 || finish S7
./counter_client $SERVICE 100 >s07.client.2.log 2>&1
expect_client s07.client.2.log 100
T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
./counter_client -N 3000 $SERVICE >s07.nap.2.log 2>&1 &
NAPPER=$!
wait_until 50 sh -c "pidin -p $NAPPER -F '%J %B' | grep -q '^REPLY  *$PROXY '" || bad "the slow request was not seen in flight"
kill -KILL "$(dstat replica.1.pid)" "$(dstat replica.2.pid)"
wait $NAPPER
cat s07.nap.2.log
check "the request in flight was refused with EIO" grep -q '^counter_client: nap=3000 failed: Input/output error$' s07.nap.2.log
expect_dstat mode SAFE_STOP
expect_dstat no_majority 1
check "a client that comes afterwards is refused with EIO" \
    sh -c "./counter_client -g $SERVICE 2>&1 | grep -q 'cannot read the total: Input/output error'"
expect_dstat refused 1
check "the remaining replica holds what was acknowledged: total=$(replica_total 0)" [ "$(replica_total 0)" = "$T" ]
stop_proxy
proxy_events
expect_log "the proxy logged the refusal" "^tmr_proxy: no majority: seq=[0-9]* refused with EIO\$"
expect_stat mode SAFE_STOP
expect_stat faults_detected 2
expect_stat faults_masked 1
expect_stat no_majority 1
expect_stat voted 103
expect_stat resyncs_completed 0
expect_stat restarts 0

echo "== S7 part 3: two replicas killed while a request that changes the state is in flight =="
# Every replica applies ADD request 50 and then waits three seconds before it replies.
start_proxy s07.proxy.3.log -d 10000 -- -f ":pause:50:3000" || finish S7
./counter_client $SERVICE 60 >s07.client.3.log 2>&1 &
CLIENT=$!
# The client's GET, its request with an unknown op and 50 ADDs received, and the last one not yet voted on.
wait_until 100 sh -c "[ \"\$(sed -n 's/^received=//p' $STATUS)\" = 52 ] && [ \"\$(sed -n 's/^voted=//p' $STATUS)\" = 51 ]" \
    || bad "request 50 was not seen in flight (received=$(dstat received) voted=$(dstat voted))"
kill -KILL "$(dstat replica.1.pid)" "$(dstat replica.2.pid)"
wait $CLIENT
grep -v '^progress' s07.client.3.log
client_counts s07.client.3.log
check "client: requests 1 to 49 answered, request 50 and the ten after it refused, 0 wrong (correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" \
    [ "$C_CORRECT" -eq 49 -a "$C_ERRORS" -eq 11 -a "$C_WRONG" -eq 0 ]
check "client: request 50 was refused with EIO" grep -q '^counter_client: request 50 failed: Input/output error$' s07.client.3.log
expect_dstat mode SAFE_STOP
expect_dstat no_majority 1
expect_dstat refused 10
# The remaining replica answers a direct question once its three seconds are over. Request 50 added 51.
LEFT=$(replica_total 0)
ACKED=$(client_acked s07.client.3.log)
check "the remaining replica had applied request 50: it holds $LEFT, the client was acknowledged $ACKED, the difference is that request's 51" \
    [ -n "$LEFT" -a "$LEFT" -eq $((ACKED + 51)) ]
check "nobody is given an answer from it" \
    sh -c "./counter_client -g $SERVICE 2>&1 | grep -q 'cannot read the total: Input/output error'"
stop_proxy
proxy_events
expect_stat mode SAFE_STOP
expect_stat faults_detected 2
expect_stat no_majority 1

echo "== S7 part 4: a second replica killed while the first one's replacement is starting =="
start_proxy s07.proxy.4.log -- -f ".r2.g2:late:0:1500" || finish S7
./counter_client -w 2000 $SERVICE $N >s07.client.4.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 500$' s07.client.4.log || bad "the client did not reach request 500"
hold_client $CLIENT
inject kill 2
if wait_until 50 sh -c "[ \"\$(sed -n 's/^replica.2.state=//p' $STATUS)\" = RESTARTING ] && [ \"\$(sed -n 's/^replica.2.gen=//p' $STATUS)\" = 2 ]"; then
    ok "status device: slot 2 is RESTARTING as generation 2, mode=$(dstat mode)"
else
    bad "slot 2 was not seen RESTARTING as generation 2 (state=$(dstat replica.2.state) gen=$(dstat replica.2.gen))"
fi
inject kill 0
wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not go to SAFE_STOP (mode=$(dstat mode))"
release_client $CLIENT
wait $CLIENT
after_safe_stop s07.client.4.log 1 yes
expect_stat resyncs_started 0
expect_stat restarts 0
expect_stat starts 4
expect_stat starts_failed 1

echo "== S7 part 5: two replicas killed at once, service declared stateless =="
start_proxy s07.proxy.5.log -r stateless || finish S7
./counter_client -x -w 2000 $SERVICE $N >s07.client.5.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 500$' s07.client.5.log || bad "the client did not reach request 500"
hold_client $CLIENT
kill -KILL "$(dstat replica.1.pid)" "$(dstat replica.2.pid)"
wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not go to SAFE_STOP (mode=$(dstat mode))"
release_client $CLIENT
wait $CLIENT
after_safe_stop s07.client.5.log 0 no

echo "== S7 part 6: the lander; two replicas crash inside the same request =="
start_guidance s07.proxy.6.log -- -S 1 -F 0:crash:150 -F 1:crash:150 || finish S7
fly s07.lander.6.log -S 1 -p 2 guidance.tmr
stop_proxy
proxy_events
expect_log "no majority at tick 150" "^tmr_proxy: no majority: seq=150 refused with EIO\$"
expect_lander_safe_stop s07.lander.6.log 150
expect_stat no_majority 1
expect_stat faults_detected 2

echo "== S7 part 7: the lander; scene 4 of the demo, seed 1 =="
# -L 300: a new replica waits before it registers its name, so that slot 0 is surely still being replaced
# three ticks after its fault. The demo does the same, to make the restart visible.
start_guidance s07.proxy.7.log -- $(./faultctl -o 1 4) -L 300 || finish S7
./faultctl 1 4
fly s07.lander.7.log -S 1 -s 4 -p 10 guidance.tmr
stop_proxy
proxy_events
expect_log "the flipped bit is found by the vote" "^tmr_proxy: fault: slot=0 gen=1 .*kind=mismatch seq=123 .*masked=yes mode=DUPLEX\$"
expect_log "the hang is found by the deadline" "^tmr_proxy: fault: slot=1 gen=1 .*kind=timeout seq=126 .*masked=no mode=SAFE_STOP\$"
expect_lander_safe_stop s07.lander.7.log 126
expect_stat no_majority 1
expect_stat resyncs_completed 0
finish S7
