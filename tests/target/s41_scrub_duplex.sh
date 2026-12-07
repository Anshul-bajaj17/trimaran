#!/bin/sh
# S41: the state scrub is made only while all three replicas are healthy.
# Slot 1 is taken to FAILED (every new generation refuses the state), so the group stays a pair.
# With -s 5 and requests going on in DUPLEX, no scrub may be begun or aborted: scrubs_started and
# scrubs_aborted must not move, and no 'scrub aborted' line may be logged after the slot failed.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

kill_leftovers

echo "== S41: no scrub in DUPLEX with a FAILED slot =="
start_proxy s41.proxy.log -s 5 -- -f ".r1.:failset:0" || finish S41

CLOG=s41.client.bg.log
./counter_client -w 1000 -u 0:24 $SERVICE 0 >"$CLOG" 2>&1 &
BG=$!
wait_until 100 grep -q '^progress 200$' "$CLOG" || bad "the client did not get under way"
inject kill 1
wait_until 300 dstat_is "replica.1.state" FAILED || bad "slot 1 did not become FAILED (state=$(dstat replica.1.state))"
P=$(progress_of "$CLOG")
wait_until 100 progress_past "$CLOG" $((P + 100)) || bad "the client did not go on with two replicas"
kill -TERM "$BG"
wait_client "$BG" 100
expect_client_clean "$CLOG"
expect_dstat mode DUPLEX
expect_dstat replica.1.state FAILED
sleep 1

S0=$(dstat scrubs_started)
A0=$(dstat scrubs_aborted)
check "the status device shows the scrub counters (started=$S0 aborted=$A0)" [ -n "$S0" ] \
    && [ -n "$A0" ]

./counter_client $SERVICE 200 >s41.client.log 2>&1
expect_client s41.client.log 200

S1=$(dstat scrubs_started)
A1=$(dstat scrubs_aborted)
check "no scrub was begun in DUPLEX over 200 requests with -s 5 (started $S0 -> $S1)" [ "$S1" = "$S0" ]
check "no scrub was aborted in DUPLEX (aborted $A0 -> $A1)" [ "$A1" = "$A0" ]
expect_dstat mode DUPLEX
expect_dstat replica.1.state FAILED
stop_proxy
finish S41
