#!/bin/sh
# S15: requests that arrive throughout a resync (PLAN.md 3.2). Added in
# stage 4.
#
# While a replica is being brought up to date the proxy takes no request
# from its channel; the test expects pidin to show clients that send in that
# time SEND-blocked on the proxy (R3). When the resync is over their requests must be
# taken, given a place in the order and sent to all three replicas, the new
# one included, each exactly once.
#
# Test options of the service make every step of one resync last about
# three seconds. At each step in turn (drain, snapshot, install,
# verify) the script waits until the status device shows that step, starts
# a new client, and checks with pidin that the client is SEND-blocked on the
# proxy while the status device still shows the same step. A fifth client
# has been sending ADD requests since before the fault and goes on after the
# resync, and a sixth sent the slow request the drain waits for.
#
# One look at a client proves little: pidin may show a client SEND-blocked
# for a moment while the proxy decides another client's request, with intake open. So
# each client is looked at five times over half a second of its step, and
# over the same half second the proxy's count of received messages must not
# move, while the fifth client, which sends every millisecond when it is
# answered, is waiting too. That is intake closed, seen from outside.
#
# Every client that sends ADD keeps to a field of its own in the total
# (counter_client -u): each of its replies must show exactly the number of
# its own requests so far. A request that was lost shows as a field that is
# behind, one that was applied twice as a field that is ahead, in that
# client's next reply.
#
# Passes when
#   - each of the four clients was seen SEND-blocked throughout half a
#     second of its step, in which the proxy received nothing
#   - every client: every request correct, 0 wrong, 0 errors
#   - the proxy received exactly the messages the clients sent, and voted on
#     every one
#   - one resync, completed, none given up
#   - the total each of the three replicas holds, read from the replica
#     itself, equals the sum of what the clients had acknowledged; the new
#     replica got the earlier requests through the snapshot and the later
#     ones as requests, none of them twice
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=5      # requests of each client that arrives during the resync
SLOT=1
kill_leftovers

echo "== S15: four clients arrive during the four steps of one resync =="
start_proxy s15.proxy.log -d 6000 -R 30000 -- \
    -f ".r$SLOT.g2:late:0:1000" \
    -f ".r0.:slowget:1:3000" -f ".r2.:slowget:1:3000" \
    -f ".r$SLOT.g2:slowset:1:3000" -f ".r$SLOT.g2:slowget:1:3000" || finish S15

./counter_client -w 1000 -u 0:20 $SERVICE 0 >s15.client.bg.log 2>&1 &
BG=$!
wait_until 100 grep -q '^progress 200$' s15.client.bg.log || bad "the first client did not get under way"

inject kill $SLOT
./counter_client -N 5000 $SERVICE >s15.client.nap.log 2>&1 &
NAPPER=$!

# arrive <step> <shift>: at that step of the resync, start a client with the field at <shift>, and check
# that it is waiting to be received.
arrive() {
    if ! wait_until 100 resync_at "$1" $SLOT 2; then
        bad "the status device never showed step $1 (resync_step=$(dstat resync_step))"
        return
    fi
    ./counter_client -u "$2:8" $SERVICE $N >"s15.client.$1.log" 2>&1 &
    eval "PID_$1=$!"
    ar_pid=$!
    if ! wait_until 30 send_blocked "$ar_pid"; then
        bad "step $1: pidin did not show client $ar_pid waiting to be received by the proxy (resync_step=$(dstat resync_step); $(pidin -p "$ar_pid" -F '%a %N %J %B' | sed 1d | tr -s ' '))"
        return
    fi
    ar_received=$(dstat received)
    # From the cut to the promotion the proxy takes nothing at all: what it had received when the first of
    # the four clients was seen waiting is what it has received at every later look.
    [ -n "$CUT_RECEIVED" ] || CUT_RECEIVED=$ar_received
    ar_seen=0
    ar_i=0
    while [ $ar_i -lt 5 ]; do
        send_blocked "$ar_pid" && send_blocked "$BG" && ar_seen=$((ar_seen + 1))
        sleep 0.1
        ar_i=$((ar_i + 1))
    done
    ar_after=$(dstat received)
    if [ $ar_seen -eq 5 ] && [ "$ar_after" = "$ar_received" ] && [ "$ar_after" = "$CUT_RECEIVED" ] && resync_at "$1" $SLOT 2; then
        ok "step $1: pidin showed client $ar_pid and the client that sends all the time waiting to be received by the proxy at each of 5 looks over half a second; the proxy received nothing in that time, nor since the cut (received=$ar_after); the step was still $1"
    else
        bad "step $1: intake was not seen closed: both clients waiting to be received at $ar_seen of 5 looks; received was $CUT_RECEIVED at the cut, $ar_received before and $ar_after after the looks; resync_step=$(dstat resync_step)"
    fi
}

CUT_RECEIVED=
PID_drain=
PID_snapshot=
PID_install=
PID_verify=
arrive drain 20
arrive snapshot 28
arrive install 36
arrive verify 44

wait_until 300 dstat_is resyncs_completed 1 || bad "the resync was not completed (resync_step=$(dstat resync_step) mode=$(dstat mode))"
SUM=0
for STEP in drain snapshot install verify; do
    eval "P=\$PID_$STEP"
    if [ -n "$P" ]; then
        wait_client "$P" 300
        expect_client s15.client.$STEP.log $N
        A=$(client_acked s15.client.$STEP.log)
        SUM=$((SUM + ${A:-0}))
    else
        bad "no client was started at step $STEP"
    fi
done
wait_client "$NAPPER" 100
check "the slow request was answered: $(cat s15.client.nap.log)" grep -q '^nap=5000 total=' s15.client.nap.log
P=$(progress_of s15.client.bg.log)
wait_until 100 progress_past s15.client.bg.log $((P + 200)) || bad "the first client did not go on after the resync"
kill -TERM "$BG"
wait_client "$BG" 100
expect_client_clean s15.client.bg.log
client_counts s15.client.bg.log
SUM=$((SUM + $(client_acked s15.client.bg.log)))

# What the clients sent: each ADD client its GET, its request with an unknown op and its ADDs; one NAP.
SENT=$((C_SENT + 2 + 4 * (N + 2) + 1))
expect_dstat received $SENT
expect_dstat voted $SENT
expect_dstat sequenced $SENT
expect_dstat mode TRIPLEX
expect_replica $SLOT HEALTHY 2
expect_totals "$SUM"
T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
for STEP in drain:20 snapshot:28 install:36 verify:44; do
    F=$(((T >> ${STEP#*:}) & 255))
    check "the field of the client that arrived at step ${STEP%:*} shows $N requests (it shows $F)" [ "$F" -eq $N ]
done
stop_proxy
proxy_events
expect_log "the resync was completed" "^tmr_proxy: resync completed: slot=$SLOT gen=2 .*state=HEALTHY mode=TRIPLEX\$"
expect_stat resyncs_started 1
expect_stat resyncs_completed 1
expect_stat resyncs_aborted 0
expect_stat snapshot_mismatch 0
expect_stat restarts 1
expect_stat starts_failed 0
expect_stat faults_detected 1
expect_stat faults_masked 1
expect_stat no_majority 0
expect_stat refused 0
expect_stat rejected 0
finish S15
