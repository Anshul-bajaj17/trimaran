#!/bin/sh
# S9 (PLAN.md 7.2 and the table in 2.3): a client is interrupted while its
# request is in flight. Passes when the proxy and the replicas stay
# consistent and the next request is correct.
#
# The replicas are told to take 60 ms over ADD requests 1, 2 and 3, so each
# interruption (after 20 ms) comes while the request is in flight:
#   request 1  the client sets a TimerTimeout() on its send
#   request 2  the client receives a signal
#   request 3  the client is killed
# Then a client sends the proxy a pulse, and a normal client runs 200
# requests. Its starting total must be the three deltas, each applied once.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

echo "== S9: a client is interrupted while its request is in flight =="
kill_leftovers
start_proxy s09.proxy.log -- -f ":pause:1:60" -f ":pause:2:60" -f ":pause:3:60" || finish S9
./edge_client $SERVICE timeout 1000 >s09.edge.log 2>&1
./edge_client $SERVICE signal 2000 >>s09.edge.log 2>&1
./edge_client $SERVICE die 4000 >>s09.edge.log 2>&1
./edge_client $SERVICE pulse >>s09.edge.log 2>&1
./edge_client $SERVICE wide >>s09.edge.log 2>&1
./counter_client $SERVICE 200 >s09.client.log 2>&1
CLIENT_RC=$?
stop_proxy
cat s09.edge.log
grep -v '^progress' s09.client.log
proxy_events

check "timeout: edge_client reported status=0 and total 1000, the voted reply" \
    grep -q '^edge_client: timeout: status=0 .* total=1000$' s09.edge.log
check "signal: edge_client reported status=0, handler_ran=1 and total 3000, the voted reply" \
    grep -q '^edge_client: signal: status=0 .* handler_ran=1 total=3000$' s09.edge.log
check "killed client: its request was applied exactly once, total 7000" \
    grep -q '^edge_client: die: child_ended_by_signal=9 status=0 .* total=7000$' s09.edge.log
check "pulse from a client: sent, and the next request still works, total 7000" \
    grep -q '^edge_client: pulse: sent=yes status=0 .* total=7000$' s09.edge.log
check "reply sized from the client's reply buffer: bytes of a 64-byte buffer beyond the reply are zeroed" \
    grep -q '^edge_client: wide: status=0 .* tail_zero=1$' s09.edge.log
check "next client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s09.client.log 200
check "the next client started from total 7000" grep -q ' first_total=7000 ' s09.client.log
expect_stat pulses_dropped 1
check "proxy: unblock requests were seen and ignored (unblock_ignored=$(pstat unblock_ignored))" \
    [ "$(pstat unblock_ignored)" -ge 2 ]
expect_stat faults_detected 0
expect_stat no_majority 0
expect_states HEALTHY HEALTHY HEALTHY

echo "== S9 part 2: a reply shorter than the client's buffer is zero-filled to the end of the buffer =="
kill_leftovers
./tmr_proxy -r off tail ./edge_client >s09.tail.proxy.log 2>&1 &
TAIL_PROXY=$!
wait_until 100 test -e /dev/name/local/tail || bad "the proxy did not attach the name tail"
./edge_client tail tail >s09.tail.log 2>&1
cat s09.tail.log
kill -TERM "$TAIL_PROXY" >/dev/null 2>&1
sleep 1
slay -f -Q -s SIGKILL tmr_proxy edge_client >/dev/null 2>&1
check "60 requests with replies of 64 and 4 bytes into a 64-byte buffer: the bytes after each reply are zero" \
    grep -q '^edge_client: tail: requests=60 bad=0$' s09.tail.log
finish S9
