#!/bin/sh
# S16: a restart that cannot be made safe must not happen. Added in stage 4.
#
# The proxy's default (-r resync) is to restart a replica that was taken out
# and to copy the state of the two others into it. That needs the service to
# give and take its state (libtmr_replica). A fresh replica of a service that
# keeps state and cannot be given it would answer differently from the two
# that kept running, and two fresh replicas would agree with each other on a
# wrong answer. So wherever the state cannot be copied the proxy must fail
# closed: the replica stays out, the group goes on as a pair, and no client
# sees a wrong answer.
#
#   part 1  a service with state and without the contract (counter_svc -C),
#           run with the proxy's defaults. One replica is killed
#   part 2  the same service; a bit flips in one replica's state
#   part 3  a service with the contract whose state is larger than the
#           contract allows (70,008 bytes): the copy is tried, refused, and
#           after the restart budget the slot is FAILED
#   part 4  a service with the contract, run with -r off: nothing is
#           restarted, as in stage 2
#   part 5  a service that does not answer at all when it gets a message it
#           does not know (counter_svc -H). The proxy's PING then gets no
#           answer, and a replica that does not answer is a replica that has
#           not started: under the default the group cannot form, and the
#           proxy must say so and leave nothing behind. With -r off, which
#           sends no PING, the same service runs
#   part 6  the first three replicas have the contract, and every replica that
#           is started later does not answer PING as the library does (a
#           test option). Such a replica cannot be given the state: each start
#           must count as failed, and the slot ends FAILED
# Passes when, in each part,
#   - both clients (2,000 requests during the fault, 300 after): every
#     request correct, 0 wrong, 0 errors
#   - the replica that was taken out is not in the group again: the mode is
#     DUPLEX, restarts=0, and two processes are left
#   - parts 1, 2 and 4: no start was even ordered (starts=3)
#   - part 5: under the default the proxy ends with an error and never
#     attaches the service name; with -r off a client is served
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
M=300

# run_part <tag> <slot> <fault: kill|flip> [proxy options...] [-- service options...]
run_part() {
    TAG=$1
    SLOT=$2
    FAULT=$3
    shift 3
    start_proxy "s16.proxy.$TAG.log" "$@" || finish S16
    echo "-- status device: restart=$(dstat restart) state_contract=$(dstat state_contract)"
    ./counter_client -w 2000 $SERVICE $N >"s16.client.$TAG.log" 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q '^progress 500$' "s16.client.$TAG.log" || bad "the client did not reach request 500"
    inject "$FAULT" "$SLOT"
    wait $CLIENT
    CLIENT_RC=$?
    grep -v '^progress' "s16.client.$TAG.log"
    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client "s16.client.$TAG.log" $N
}

# after_part <tag> <final state of the slot> <starts> <starts_failed>
after_part() {
    wait_until 100 dstat_is "replica.$SLOT.state" "$2" || bad "slot $SLOT did not become $2"
    sleep 1 # nothing is waited for: only to see that nothing is started afterwards
    expect_dstat "replica.$SLOT.state" "$2"
    expect_dstat mode DUPLEX
    expect_dstat starts "$3"
    ./counter_client $SERVICE $M >"s16.client2.$1.log" 2>&1
    expect_client "s16.client2.$1.log" $M
    check "two counter_svc processes are left" svc_count_is 2
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' "s16.client2.$1.log")" "$(others "$SLOT")"
    stop_proxy
    proxy_events
    expect_stat mode DUPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat restarts 0
    expect_stat resyncs_completed 0
    expect_stat starts "$3"
    expect_stat starts_failed "$4"
    expect_stat no_majority 0
    expect_stat refused 0
}

kill_leftovers
echo "== S16 part 1: a service without the state contract, proxy defaults, one replica killed =="
run_part 1 1 kill -- -C
expect_dstat restart resync
expect_dstat state_contract no
after_part 1 DOWN 3 0
expect_log "the proxy said at the start that it cannot restart this service" \
    "^tmr_proxy: state contract: .*not answered.*stay"
expect_stat resyncs_started 0
expect_stat detect_crash 1

echo "== S16 part 2: a service without the state contract, a bit of one replica's state flips =="
run_part 2 2 flip -- -C
expect_dstat state_contract no
after_part 2 DOWN 3 0
expect_stat resyncs_started 0
expect_stat detect_mismatch 1

echo "== S16 part 3: a state that is larger than the contract allows =="
run_part 3 0 kill -- -p 70000
expect_dstat state_contract yes
after_part 3 FAILED 8 5
expect_log_count "resyncs given up because the state could not be had" \
    "^tmr_proxy: resync aborted: slot=0 gen=[2-6] step=snapshot kind=snapshot_error\([^)]*\) mode=DUPLEX\$" 5
expect_stat resyncs_started 5
expect_stat resyncs_aborted 5
expect_stat snapshot_mismatch 0
expect_stat replicas_failed 1

echo "== S16 part 4: a service with the state contract, run with -r off =="
run_part 4 2 kill -r off
expect_dstat restart off
expect_dstat state_contract not_asked
after_part 4 DOWN 3 0
expect_stat resyncs_started 0

echo "== S16 part 5: a service that does not answer a message it does not know =="
PLOG=s16.proxy.5.log
./tmr_proxy -t 300 $SERVICE ./counter_svc -H >"$PLOG" 2>&1 &
PROXY=$!
if wait_until 150 sh -c "! kill -0 $PROXY"; then
    wait "$PROXY"
    PROXY_RC=$?
else
    bad "tmr_proxy is still running"
    kill -KILL "$PROXY"
    wait "$PROXY"
    PROXY_RC=never
fi
grep '^tmr_proxy: start failed: ' "$PLOG" | head -2
grep -E '^tmr_proxy: (failed|fatal): ' "$PLOG"
check "under the default the proxy ended with an error (exit status $PROXY_RC)" [ "$PROXY_RC" = 1 ]
check "it said why: the group cannot form" grep -q '^tmr_proxy: fatal: replica slot=[0-2] did not start in 5 attempts; the group cannot form$' "$PLOG"
check "every start ended at the start deadline, with the PING unanswered" \
    sh -c "[ \$(grep -c '^tmr_proxy: start failed: slot=[0-2] gen=[1-5] .* kind=start_timeout ' $PLOG) -ge 5 ] && grep -q '^counter_svc: $SERVICE.r[0-2].g1 not answering a message of type 0x7a52\$' $PLOG"
check "it never attached the service name" sh -c "! grep -q '^tmr_proxy: serving ' $PLOG && ! test -e /dev/name/local/$SERVICE"
check "it left no replica behind" svc_count_is 0
start_proxy s16.proxy.5off.log -r off -- -H || finish S16
./counter_client $SERVICE $M >s16.client.5.log 2>&1
expect_client s16.client.5.log $M
expect_dstat mode TRIPLEX
expect_dstat state_contract not_asked
stop_proxy
proxy_events

echo "== S16 part 6: a replacement that has lost the state contract =="
run_part 6 1 kill -- -f ".r1.:nocontract:1"
expect_dstat state_contract yes
after_part 6 FAILED 8 5
expect_log_count "starts that failed because the new replica did not answer PING as the library does" \
    "^tmr_proxy: start failed: slot=1 gen=[2-6] .* kind=no_contract " 5
expect_log_count "replicas that said they ran without the contract" \
    "^counter_svc: counter.r1.g[2-6] running without the state contract\$" 5
expect_stat resyncs_started 0
expect_stat replicas_failed 1
finish S16
