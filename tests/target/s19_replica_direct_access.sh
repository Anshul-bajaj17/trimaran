#!/bin/sh
# S19: a replica answers its proxy and nobody else. Added after the review of
# stage 4 (its finding F1).
#
# The proxy refuses a client that sends it one of the control messages (S17,
# part 5). But every replica registers a name of its own, the status device
# shows those names to every reader, and a message sent to such a name does
# not pass through the proxy: nothing votes on it. A SET_STATE sent to each
# of the three names changes all three states alike, and the vote then
# agrees with the result. An ordinary request sent to all three does the
# same; sent to one, it makes that replica differ and costs the group a
# replica.
#
# So libtmr_replica reads with MsgInfo() who sent each message and answers
# only the process that started the replica.
#
#   part 1  a process that is not the proxy sends the control messages
#           straight to each replica's name: PING, GET_STATE, DIGEST,
#           SET_STATE and one with an unknown op
#   part 2  the same process sends the service's own requests straight to
#           each replica: a GET and an ADD
#   part 3  the proxy itself is still answered: a replica is killed and its
#           replacement is given the state, which takes GET_STATE and
#           SET_STATE from the proxy
#   part 4  the rule is the library's and holds without a proxy: a service
#           started by this script answers this script's clients only if it
#           was started as a bare service (counter_svc -B). Bare opens the
#           service's own requests to every sender and nothing else: PING,
#           GET_STATE, SET_STATE and DIGEST are taken from the parent only,
#           in every mode (decided on 25 November 2026). A bare service
#           started by a relay (ctl_client -r) takes them from the relay
# Passes when
#   - every message of parts 1 and 2 is refused with EPERM
#   - no replica's total changed, the proxy saw no fault, and a client that
#     comes afterwards is answered from the total that was there before
#   - part 3: the resync is completed and all three hold the total
#   - part 4: without -B every message is refused. With -B the service's
#     own requests are answered from anyone, its control messages are
#     refused from anyone but its parent and change nothing, and from its
#     parent they are answered
cd "$(dirname "$0")" || exit 2
. ./lib.sh

# expect_refused <description> <command...>: the command's output says the service answered EPERM
expect_refused() {
    xr_desc=$1
    shift
    xr_out=$(bounded 100 "$@" 2>&1)
    if echo "$xr_out" | grep -q 'Operation not permitted$'; then
        ok "$xr_desc: $(echo "$xr_out" | grep 'Operation not permitted$' | head -1)"
    else
        bad "$xr_desc: '$(echo "$xr_out" | head -1)', expected a refusal with EPERM"
    fi
}

kill_leftovers

echo "== S19: three replicas behind a proxy, and a total to protect =="
start_proxy s19.proxy.log || finish S19
./counter_client $SERVICE 100 >s19.client.1.log 2>&1
expect_client s19.client.1.log 100
T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
echo "-- total after 100 requests: $T"
expect_dstat state_contract yes
for S in 0 1 2; do
    P=$(dstat replica.$S.pid)
    check "slot $S (pid $P) was started by the proxy (pid $PROXY): its parent pid is the proxy's" \
        sh -c "pidin -p $P -F '%e' | sed 1d | grep -q '^ *$PROXY *\$'"
done
ls -l /dev/name/local/ | grep "$SERVICE"

echo "== S19 part 1: control messages sent straight to each replica =="
for S in 0 1 2; do
    NAME=$(dstat replica.$S.name)
    expect_ctl "ping: error=EPERM" "$NAME" ping
    expect_ctl "get: error=EPERM" "$NAME" get
    expect_ctl "digest: error=EPERM" "$NAME" digest
    expect_ctl "set: error=EPERM" "$NAME" set "$(le64 999)"
    expect_ctl "raw: error=EPERM" "$NAME" raw 9 0 0
done
expect_totals "$T"

echo "== S19 part 2: the service's own requests sent straight to each replica =="
for S in 0 1 2; do
    NAME=$(dstat replica.$S.name)
    expect_refused "GET sent to $NAME" ./counter_client -g "$NAME"
    expect_refused "ADD sent to $NAME" ./counter_client -a 5 "$NAME"
done
expect_totals "$T"
expect_dstat mode TRIPLEX
expect_dstat faults_detected 0
./counter_client $SERVICE 50 >s19.client.2.log 2>&1
expect_client s19.client.2.log 50
check "the next client was answered from the total that was there before ($T)" \
    grep -q " first_total=$T " s19.client.2.log
T=$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s19.client.2.log)
expect_totals "$T"
expect_dstat faults_detected 0
# What reached the proxy: the two clients, each with a GET and an unknown op besides its requests, and the
# four GETs with which this script read the group's total. Nothing that was sent to a replica is among them.
expect_dstat received $((100 + 2 + 50 + 2 + 4))
expect_dstat rejected 0

echo "== S19 part 3: the proxy is still answered: a replica is replaced and given the state =="
inject kill 1
wait_until 100 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 1 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]" \
    || bad "the replica did not come back (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted))"
expect_replica 1 HEALTHY 2
expect_totals "$T"
NAME=$(dstat replica.1.name)
expect_ctl "set: error=EPERM" "$NAME" set "$(le64 999)"
expect_refused "ADD sent to $NAME" ./counter_client -a 5 "$NAME"
./counter_client $SERVICE 50 >s19.client.3.log 2>&1
expect_client s19.client.3.log 50
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s19.client.3.log)"
stop_proxy
proxy_events
expect_stat mode TRIPLEX
expect_stat faults_detected 1
expect_stat detect_crash 1
expect_stat detect_mismatch 0
expect_stat resyncs_completed 1
expect_stat resyncs_aborted 0
expect_stat no_majority 0
expect_stat refused 0

echo "== S19 part 4: without a proxy: a service answers this script's clients only if it is started bare =="
# This script's shell starts both services, so the shell is the process each of them would answer; the
# clients are other processes.
./counter_svc lone.r0.g1 >s19.lone.log 2>&1 &
./counter_svc -B bare.r0.g1 >s19.bare.log 2>&1 &
wait_until 50 test -e /dev/name/local/lone.r0.g1 || bad "counter_svc lone.r0.g1 did not register its name"
wait_until 50 test -e /dev/name/local/bare.r0.g1 || bad "counter_svc -B bare.r0.g1 did not register its name"
expect_ctl "ping: error=EPERM" lone.r0.g1 ping
expect_ctl "set: error=EPERM" lone.r0.g1 set "$(le64 999)"
expect_refused "GET sent to lone.r0.g1" ./counter_client -g lone.r0.g1
expect_refused "ADD sent to lone.r0.g1" ./counter_client -a 5 lone.r0.g1
echo "-- bare: the service's own requests from anyone, control messages from nobody but the parent"
expect_ctl "ping: error=EPERM" bare.r0.g1 ping
expect_ctl "get: error=EPERM" bare.r0.g1 get
expect_ctl "digest: error=EPERM" bare.r0.g1 digest
expect_ctl "set: error=EPERM" bare.r0.g1 set "$(le64 999)"
expect_ctl "raw: error=EPERM" bare.r0.g1 raw 9 0 0
echo "-- bare: a request with the control type but another magic is the service's own request, not a control message"
bounded 100 ./ctl_client bare.r0.g1 badmagic >s19.badmagic.txt 2>&1
cat s19.badmagic.txt
check "the bare service got a reply to the wrong-magic message" grep -q '^ctl_client: badmagic: ' s19.badmagic.txt
check "the wrong-magic message was passed to the service, not refused as a control message (no EPERM)" sh -c "! grep -q EPERM s19.badmagic.txt"
check "the bare service answers a client: it holds the total it started with, 0" \
    sh -c "./counter_client -g bare.r0.g1 | grep -q '^total=0\$'"
check "the bare service answers an ADD" sh -c "./counter_client -a 5 bare.r0.g1 | grep -q '^add=5 total=5\$'"
echo "-- bare, started by a relay: the relay is its parent, and its control messages are answered"
./ctl_client -r relayed.r0.g1 ./counter_svc -B relayed.r0.g1 >s19.relayed.log 2>&1 &
wait_until 50 test -e /dev/name/local/relayed.r0.g1.via || bad "the relay did not register relayed.r0.g1.via"
expect_ctl "ping: status=0 magic=ok version=1 state_max=65536" relayed.r0.g1.via ping
expect_ctl "set: status=0" relayed.r0.g1.via set "$(le64 999)"
expect_ctl "set: error=EPERM" relayed.r0.g1 set "$(le64 7)"
expect_ctl "ping: error=EPERM" relayed.r0.g1 ping
check "the relayed service holds the total its parent set, 999" \
    sh -c "./counter_client -g relayed.r0.g1 | grep -q '^total=999\$'"
check "the relayed service answers an ADD from a client" \
    sh -c "./counter_client -a 5 relayed.r0.g1 | grep -q '^add=5 total=1004\$'"
finish S19
