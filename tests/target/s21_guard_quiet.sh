#!/bin/sh
# S21: the intake guard stays quiet in a group that is merely idle, or
# merely stopped. Added on 25 November 2026, before the demo.
#
# The proxy ends itself when it has gone longer without taking a request
# than its deadlines allow (intake_guard() in src/proxy/voter.c, PLAN.md
# 2.5): twice the sum of the request deadline and the resync deadline, and one second
# of grace. That limit is about a closed intake, not about an empty one. A
# group that nobody sends to, a group in SAFE_STOP, and a group whose third
# replica takes a long time to start all take no request for as long as
# they like, and none of them may be ended for it.
#
# The proxy runs with -d 100 -R 300, so the limit is 800 ms and the guard
# would fire about 1.8 s into a closed intake. Each part lets the group
# stand for 5 s, nearly three times that.
#   part 1  TRIPLEX, nothing sent
#   part 2  DUPLEX: one replica killed under -r off, the slot stays DOWN,
#           nothing sent
#   part 3  a replica that takes 5 s to register its name, under a start
#           deadline of 8 s: the group is DUPLEX with the slot RESTARTING
#           for longer than the limit, first idle, then with a client. Then
#           the replica comes up and is resynced
#   part 4  SAFE_STOP: two replicas killed, nothing sent; then a client that
#           is refused
# Since the state scrub (stage 6), which closes intake as a resync does:
#   part 5  a scrub after every request (-s 1) under a client that sends
#           without a pause, for 5 s: intake is closed again and again, and
#           open in between
#   part 6  the same with replicas whose first generations take 200 ms over
#           every DIGEST, two thirds of the resync deadline: one closed
#           stretch after another, each inside the limit, for 5 s; and then
#           a replica is killed and resynced, so that a state copy comes
#           among the scrubs
# Passes when, in each part,
#   - the proxy is still running after the wait, and its log has no fatal
#     line
#   - it then answers a client as its mode says: correct answers, or EIO in
#     SAFE_STOP
#   - it stops on SIGTERM with exit status 0
cd "$(dirname "$0")" || exit 2
. ./lib.sh

WAIT=50 # tenths of a second

# stood_still <what>: the proxy is still running after WAIT and has said nothing fatal
stood_still() {
    sleep $((WAIT / 10))
    check "$1: the proxy is still running after $((WAIT / 10)) s" running "$PROXY"
    if grep -q 'fatal' "$PLOG"; then
        bad "$1: the proxy's log has a fatal line: $(grep fatal "$PLOG" | head -1)"
    else
        ok "$1: no fatal line in the proxy's log"
    fi
}

# stopped_clean: SIGTERM, exit status 0
stopped_clean() {
    stop_proxy
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    if grep -q 'fatal' "$PLOG"; then
        bad "the proxy's log has a fatal line: $(grep fatal "$PLOG" | head -1)"
    fi
}

kill_leftovers

echo "== S21 part 1: TRIPLEX, idle =="
start_proxy s21.proxy.1.log -d 100 -R 300 || finish S21
./counter_client $SERVICE 20 >s21.client.1.log 2>&1
expect_client s21.client.1.log 20
stood_still "TRIPLEX, idle"
expect_dstat mode TRIPLEX
./counter_client -s $SERVICE 20 >s21.client.2.log 2>&1
expect_client s21.client.2.log 20
stopped_clean

echo "== S21 part 2: DUPLEX with a slot DOWN, idle =="
start_proxy s21.proxy.2.log -d 100 -R 300 -r off || finish S21
./counter_client $SERVICE 20 >s21.client.3.log 2>&1
expect_client s21.client.3.log 20
kill -KILL "$(dstat replica.0.pid)"
wait_until 50 dstat_is mode DUPLEX || bad "the group did not go to DUPLEX (mode=$(dstat mode))"
stood_still "DUPLEX, idle"
expect_dstat mode DUPLEX
./counter_client -s $SERVICE 20 >s21.client.4.log 2>&1
expect_client s21.client.4.log 20
stopped_clean

echo "== S21 part 3: a replica that takes longer than the limit to start =="
start_proxy s21.proxy.3.log -d 100 -R 300 -t 8000 -- -f .r1.:late:1:5000 || finish S21
./counter_client $SERVICE 20 >s21.client.5.log 2>&1
expect_client s21.client.5.log 20
kill -KILL "$(dstat replica.1.pid)"
wait_until 50 dstat_is replica.1.state RESTARTING || bad "slot 1 was not seen RESTARTING ($(dstat replica.1.state))"
sleep 2
check "slot 1 is still RESTARTING 2 s later, beyond the limit" dstat_is replica.1.state RESTARTING
expect_dstat mode DUPLEX
check "the proxy is still running" running "$PROXY"
./counter_client -s $SERVICE 20 >s21.client.6.log 2>&1
expect_client s21.client.6.log 20
wait_until 100 dstat_is mode TRIPLEX || bad "slot 1 did not come back (mode=$(dstat mode))"
expect_dstat resyncs_completed 1
stood_still "a slow start, then TRIPLEX and idle"
./counter_client -s $SERVICE 20 >s21.client.7.log 2>&1
expect_client s21.client.7.log 20
stopped_clean
expect_stat starts_failed 0

echo "== S21 part 4: SAFE_STOP, idle =="
start_proxy s21.proxy.4.log -d 100 -R 300 || finish S21
./counter_client $SERVICE 20 >s21.client.8.log 2>&1
expect_client s21.client.8.log 20
kill -KILL "$(dstat replica.0.pid)" "$(dstat replica.1.pid)"
wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not go to SAFE_STOP (mode=$(dstat mode))"
stood_still "SAFE_STOP, idle"
expect_dstat mode SAFE_STOP
check "a client is refused with EIO" \
    sh -c "./counter_client -g $SERVICE 2>&1 | grep -q 'cannot read the total: Input/output error'"
stood_still "SAFE_STOP, after a refusal"
stopped_clean
expect_stat mode SAFE_STOP

# scrubbed <part> <client log>: a client that sends until it is stopped has run for WAIT under scrubs
scrubbed() {
    ./counter_client -s $SERVICE 0 >"$2" 2>&1 &
    sc_client=$!
    stood_still "$1"
    expect_dstat mode TRIPLEX
    check "$1: scrubs were completed all the while (scrubs_completed=$(dstat scrubs_completed))" \
        [ "$(dstat scrubs_completed)" -ge 10 ]
    kill -TERM "$sc_client"
    wait_client "$sc_client" 100
    expect_client_clean "$2"
}

echo "== S21 part 5: a scrub after every request, under load =="
start_proxy s21.proxy.5.log -d 100 -R 300 -s 1 || finish S21
scrubbed "scrubs under load" s21.client.9.log
stopped_clean
expect_stat faults_detected 0
expect_stat scrubs_aborted 0

echo "== S21 part 6: scrubs whose digests take two thirds of the resync deadline, then a resync =="
# The first generations only (".g1"): a replica that is resynced must give its state back inside the same 300 ms.
start_proxy s21.proxy.6.log -d 100 -R 300 -s 1 -- -f .g1:slowget:0:200 || finish S21
scrubbed "slow scrubs under load" s21.client.10.log
./counter_client -s $SERVICE 0 >s21.client.11.log 2>&1 &
CLIENT=$!
sleep 1
kill -KILL "$(dstat replica.2.pid)"
wait_until 100 dstat_is resyncs_completed 1 || bad "slot 2 was not resynced (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed))"
sleep 1
check "the proxy is still running after a resync among the scrubs" running "$PROXY"
kill -TERM "$CLIENT"
wait_client "$CLIENT" 100
expect_client_clean s21.client.11.log
stopped_clean
expect_stat faults_detected 1
expect_stat faults_masked 1
expect_stat mode TRIPLEX
finish S21
