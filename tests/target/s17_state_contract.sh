#!/bin/sh
# S17: the state contract itself (PLAN.md 2.9), without a resync. Added in
# stage 4.
#
# libtmr_replica is what a service links so that the proxy can copy its
# state. Parts 1 to 4 test it on single counter_svc processes with no proxy:
# ctl_client sends them the control messages the proxy would send. The
# library takes control messages from one process only, the one that started
# the service, whatever its options say (S19). So each service here is
# started by a relay, ctl_client -r <name>, which is its parent and passes on
# what is sent to <name>.via; the control messages of this script go there.
# The services are also started bare (counter_svc -B), so that this script's
# clients may send them ordinary requests directly; a replica behind a proxy
# answers nothing but that proxy, and S19 tests that.
#   1  PING, GET_STATE, DIGEST and SET_STATE do what include/tmr/protocol.h
#      says; a state that was set is the state that is then held and given;
#      the service goes on answering its clients from it; malformed control
#      messages are refused and change nothing
#   2  a state of some size (the total and 1,000 more bytes) is copied from
#      one service to another by hand and arrives byte for byte; so is one
#      of exactly the largest size, 65,536 bytes, and one of no bytes at
#      all. A SET_STATE that carries fewer bytes than it announces is
#      refused and changes nothing
#   3  a state that is larger than the contract allows is refused, not cut
#   4  a service that does not link the library answers PING with its own
#      error, so the proxy can tell that it has no contract
# Part 5 is about the proxy:
#   5  the control messages are the proxy's own. A client that sends one to
#      the service name is refused with EPERM and nothing reaches a replica.
#      Without that, any client could overwrite the state of all three
#      replicas at once, and the vote would agree with the result.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

# expect_total <name> <total>
expect_total() {
    x_t=$(./counter_client -g "$1" | sed -n 's/^total=//p')
    if [ "$x_t" = "$2" ]; then
        ok "$1 holds total=$2"
    else
        bad "$1 holds total=$x_t, expected $2"
    fi
}

# start_bare <name> [counter_svc options...]: a bare service, started by a relay that is its parent.
# Control messages for it go to <name>.via.
start_bare() {
    sb_name=$1
    shift
    ./ctl_client -r "$sb_name" ./counter_svc -B "$@" "$sb_name" >>s17.svc.log 2>&1 &
    wait_until 50 test -e "/dev/name/local/$sb_name.via" || bad "counter_svc -B $* $sb_name: the relay did not register $sb_name.via"
}

kill_leftovers
: >s17.svc.log

echo "== S17 part 1: the four control messages, on one service =="
A=bare.r0.g1
start_bare $A
expect_ctl "ping: status=0 magic=ok version=1 state_max=65536" $A.via ping
./counter_client $A 100 >s17.client.1.log 2>&1
expect_client s17.client.1.log 100
T=$(./counter_client -g $A | sed -n 's/^total=//p')
echo "-- total after 100 requests: $T"
GOT=$(./ctl_client $A.via get)
echo "-- $GOT"
D=$(echo "$GOT" | sed -n 's/.* digest=//p')
check "GET_STATE gives 8 bytes, the total" [ "${GOT% digest=*}" = "ctl_client: get: status=8 bytes=$(le64 "$T")" ]
expect_ctl "digest: status=0 digest=$D" $A.via digest
expect_ctl "set: status=0" $A.via set "$(le64 123456789)"
expect_total $A 123456789
expect_ctl "get: status=8 bytes=$(le64 123456789) digest=$(./ctl_client $A.via digest | sed -n 's/.* digest=//p')" $A.via get
check "the digest changed with the state" [ "$(./ctl_client $A.via digest | sed -n 's/.* digest=//p')" != "$D" ]
./counter_client $A 50 >s17.client.2.log 2>&1
expect_client s17.client.2.log 50
T=$(./counter_client -g $A | sed -n 's/^total=//p')
echo "-- malformed control messages; the total is $T and must stay"
expect_ctl "set: error=EINVAL" $A.via set 0102
expect_ctl "raw: error=ENOSYS" $A.via raw 9 0 0
expect_ctl "raw: error=EINVAL" $A.via raw 1 4 0
expect_ctl "raw: error=EINVAL" $A.via raw 1 0 7
expect_ctl "raw: error=EINVAL" $A.via raw 2 8 0
expect_ctl "raw: error=EBADMSG" $A.via raw 3 16 0 0102
expect_ctl "raw: error=EMSGSIZE" $A.via raw 3 70000 0
expect_total $A "$T"
expect_ctl "ping: status=0 magic=ok version=1 state_max=65536" $A.via ping

echo "== S17 part 2: a state of 1,008 bytes copied from one service to another =="
B=pad.r0.g1
C=pad.r1.g1
start_bare $B -p 1000
start_bare $C -p 1000
./counter_client $B 300 >s17.client.3.log 2>&1
expect_client s17.client.3.log 300
T=$(./counter_client -g $B | sed -n 's/^total=//p')
expect_total $C 0
DB=$(./ctl_client $B.via digest | sed -n 's/.* digest=//p')
check "GET_STATE gives 1,008 bytes" sh -c "./ctl_client $B.via get | grep -q '^ctl_client: get: status=1008 '"
expect_ctl "copy: bytes=1008 digest=$DB set=0 verify=same" $B.via copy $C.via
expect_total $C "$T"
expect_ctl "digest: status=0 digest=$DB" $C.via digest
echo "-- a SET_STATE that carries fewer bytes than its header says, to a service whose state has the length it says"
# The service of part 1 refuses this message by itself, because the announced length is not the length
# of its state. This one's state has the announced length, 1,008 bytes; two arrive. Only the library
# stands between the service and a state made of those two bytes and 1,006 left over from the last one.
expect_ctl "raw: error=EBADMSG" $C.via raw 3 1008 0 0102
expect_total $C "$T"
expect_ctl "digest: status=0 digest=$DB" $C.via digest
echo "-- the smallest state there is, 0 bytes (counter_svc -Z)"
start_bare nil.r0.g1 -Z
start_bare nil.r1.g1 -Z
expect_ctl "get: status=0 bytes= digest=$(./ctl_client nil.r0.g1.via digest | sed -n 's/.* digest=//p')" nil.r0.g1.via get
DZ=$(./ctl_client nil.r0.g1.via digest | sed -n 's/.* digest=//p')
expect_ctl "copy: bytes=0 digest=$DZ set=0 verify=same" nil.r0.g1.via copy nil.r1.g1.via
expect_ctl "set: error=EINVAL" nil.r1.g1.via set 01
echo "-- the largest state the contract allows, 65,536 bytes"
start_bare max.r0.g1 -p 65528
start_bare max.r1.g1 -p 65528
./counter_client max.r0.g1 300 >s17.client.max.log 2>&1
expect_client s17.client.max.log 300
DM=$(./ctl_client max.r0.g1.via digest | sed -n 's/.* digest=//p')
expect_ctl "copy: bytes=65536 digest=$DM set=0 verify=same" max.r0.g1.via copy max.r1.g1.via
expect_total max.r1.g1 "$(./counter_client -g max.r0.g1 | sed -n 's/^total=//p')"
echo "-- a state of the wrong length is refused and changes nothing"
expect_ctl "copy: bytes=8 set_error=EINVAL" $A.via copy $C.via
expect_total $C "$T"

echo "== S17 part 3: a state larger than the contract allows =="
E=big.r0.g1
start_bare $E -p 70000
expect_ctl "ping: status=0 magic=ok version=1 state_max=65536" $E.via ping
expect_ctl "get: error=EMSGSIZE" $E.via get
expect_ctl "digest: error=EMSGSIZE" $E.via digest
./counter_client $E 10 >s17.client.4.log 2>&1
expect_client s17.client.4.log 10

echo "== S17 part 4: a service without the library =="
F=plain.r0.g1
start_bare $F -C
expect_ctl "ping: error=EINVAL" $F.via ping
expect_ctl "get: error=EINVAL" $F.via get
./counter_client $F 10 >s17.client.5.log 2>&1
expect_client s17.client.5.log 10
cat s17.svc.log
slay -f -Q -s SIGKILL counter_svc ctl_client >/dev/null 2>&1

echo "== S17 part 5: a client sends control messages to the proxy =="
start_proxy s17.proxy.log || finish S17
./counter_client $SERVICE 200 >s17.client.6.log 2>&1
expect_client s17.client.6.log 200
T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
expect_ctl "ping: error=EPERM" $SERVICE ping
expect_ctl "get: error=EPERM" $SERVICE get
expect_ctl "digest: error=EPERM" $SERVICE digest
expect_ctl "set: error=EPERM" $SERVICE set "$(le64 999)"
expect_ctl "raw: error=EPERM" $SERVICE raw 9 0 0
expect_totals "$T"
expect_dstat rejected 5
expect_dstat mode TRIPLEX
./counter_client $SERVICE 200 >s17.client.7.log 2>&1
expect_client s17.client.7.log 200
stop_proxy
proxy_events
expect_stat rejected 5
expect_stat faults_detected 0
finish S17
