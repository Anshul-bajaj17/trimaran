#!/bin/sh
# S13: the status device /dev/tmr/<group>/status (PLAN.md 2.8). Added in
# stage 3; its acceptance line is "cat /dev/tmr/counter/status matches the
# test's own counts".
#
#   1  While the group is forming the device is already there and says
#      STARTING, and the service name is not attached yet.
#   2  The file: read-only, key=value lines, the configuration the proxy was
#      started with, and the same text whether it is read in one piece or
#      seven bytes at a time.
#   3  The counters against the test's own counts: requests sent by two
#      clients, a pulse, two messages the proxy rejects, and what each
#      replica answered.
#   4  Reading it while a client runs: every picture is consistent, the
#      numbers only grow, and the client is not disturbed. Nor by a reader
#      that opens the file and sits on it.
#   5  A fault, with -r off: one replica DOWN, DUPLEX, pid 0.
#   6  Two groups have two devices. When a proxy ends, its device is gone.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

kill_leftovers

echo "== S13: the device while the group is forming (slot 2 hangs at every start, start deadline 400 ms) =="
./tmr_proxy -t 400 $SERVICE ./counter_svc -f ".r2.:stall:0" >s13.proxy.forming.log 2>&1 &
PROXY=$!
PLOG=s13.proxy.forming.log
# A picture in which slots 0 and 1 are up and slot 2 is being started. That is so for 400 ms at a time,
# five times over, so one of the first tries has it.
I=0
while [ $I -lt 40 ]; do
    cat "$STATUS" >s13.status.forming.txt 2>/dev/null
    [ "$(grep -c -e '^replica.[01].state=HEALTHY$' -e '^replica.2.state=RESTARTING$' s13.status.forming.txt)" -eq 3 ] && break
    sleep 0.05
    I=$((I + 1))
done
grep -E '^(mode|replica\.[0-9]\.state)=' s13.status.forming.txt | tr '\n' ' '
echo
check "mode is STARTING" grep -q '^mode=STARTING$' s13.status.forming.txt
check "slots 0 and 1 are HEALTHY and waiting" \
    sh -c "grep -q '^replica.0.state=HEALTHY\$' s13.status.forming.txt && grep -q '^replica.1.state=HEALTHY\$' s13.status.forming.txt"
check "slot 2 is RESTARTING" grep -q '^replica.2.state=RESTARTING$' s13.status.forming.txt
check "the service name is not attached while the group is forming" sh -c "! test -e /dev/name/local/$SERVICE"
if wait_until 100 sh -c "! kill -0 $PROXY"; then
    wait "$PROXY"
    check "the proxy gave up when slot 2 had used its budget (exit status 1)" [ $? -eq 1 ]
else
    bad "the proxy is still running"
    kill -KILL "$PROXY"
fi
check "the device is gone with the proxy" sh -c "! test -e $STATUS"
expect_svc_count 0 "no replica is left"

echo "== S13: the file and the configuration =="
start_proxy s13.proxy.log -d 150 -r stateless -R 700 -n 4 -t 1500 -P 45 -b 6 || finish S13
ls -l /dev/tmr/$SERVICE
check "it is a regular file that everyone may read and no one may write" \
    sh -c "ls -l $STATUS | grep -q '^-r--r--r-- '"
cat "$STATUS" >s13.status.first.txt
check "every line is key=value ($(grep -c . s13.status.first.txt) lines)" \
    sh -c "[ \$(grep -c . s13.status.first.txt) -ge 40 ] && ! grep -qv '^[a-z_0-9.]*=[A-Za-z0-9_.-]*\$' s13.status.first.txt"
expect_dstat group $SERVICE
expect_dstat mode TRIPLEX
expect_dstat restart stateless
expect_dstat state_contract not_asked
expect_dstat resync_ms 700
expect_dstat resync_step idle
expect_dstat resync_slot -1
expect_dstat deadline_ms 150
expect_dstat restart_budget 4
expect_dstat start_ms 1500
expect_dstat supervisor_prio 45
expect_dstat replica_prio 6
for S in 0 1 2; do
    expect_replica $S HEALTHY 1
    P=$(dstat replica.$S.pid)
    check "slot $S: pid $P is a running counter_svc registered as $SERVICE.r$S.g1" \
        sh -c "pidin -p $P -F '%A' | grep -q 'counter_svc.* $SERVICE.r$S.g1 *\$'"
done
check "writing to it is refused" sh -c "! echo reset >$STATUS"
check "and it still reads the same afterwards" sh -c "cat $STATUS | cmp -s - s13.status.first.txt"
check "read seven bytes at a time it gives the same text" \
    sh -c "dd if=$STATUS bs=7 2>/dev/null | cmp -s - s13.status.first.txt"
echo "-- the proxy's threads (tid name prio state) --"
pidin -P tmr_proxy -F "%b %h %p %J" | sed 1d

echo "== S13: the counters against the test's own counts =="
N1=1000
N2=500
./counter_client $SERVICE $N1 >s13.client.1.log 2>&1
RC1=$?
expect_client s13.client.1.log $N1
# One GET, one request with an unknown op, N1 ADD.
SENT=$((N1 + 2))
expect_dstat received $SENT
expect_dstat voted $SENT
expect_dstat sequenced $SENT
for S in 0 1 2; do
    expect_dstat replica.$S.agreed $SENT
done
./counter_client -x $SERVICE $N2 >s13.client.2.log 2>&1
RC2=$?
expect_client s13.client.2.log $N2
SENT=$((SENT + N2 + 2))
expect_dstat received $SENT
expect_dstat voted $SENT
# edge_client pulse: one pulse, which the proxy drops and counts, then one GET.
./edge_client $SERVICE pulse >s13.edge.log 2>&1
cat s13.edge.log
SENT=$((SENT + 1))
expect_dstat pulses_dropped 1
expect_dstat received $SENT
expect_dstat voted $SENT
# Two messages the proxy answers itself: one that begins like a QNX I/O message (ENOSYS) and one that is
# too long (EMSGSIZE). Neither reaches a replica. Each is followed by one GET.
./edge_client $SERVICE io >>s13.edge.log 2>&1
./edge_client $SERVICE big >>s13.edge.log 2>&1
sed 1d s13.edge.log
check "the I/O message was answered ENOSYS" \
    grep -q '^edge_client: io: sent_bytes=16 status=-1 result="Function not implemented" then status=0 ' s13.edge.log
check "the 8192-byte message was answered EMSGSIZE" \
    grep -q '^edge_client: big: sent_bytes=8192 status=-1 result="Message too long" then status=0 ' s13.edge.log
expect_dstat rejected 2
expect_dstat received $((SENT + 4))
expect_dstat voted $((SENT + 2))
expect_dstat sequenced $((SENT + 2))
for S in 0 1 2; do
    expect_dstat replica.$S.agreed $((SENT + 2))
done
SENT=$((SENT + 4))
check "both clients exit status 0" [ "$RC1" -eq 0 -a "$RC2" -eq 0 ]
expect_dstat faults_detected 0
expect_dstat starts 3
expect_dstat restarts 0

echo "== S13: reading the device while a client runs =="
N3=20000
BEFORE=$(dstat received)
./counter_client -x $SERVICE $N3 >s13.client.3.log 2>&1 &
CLIENT=$!
( exec 3<"$STATUS"; read -r FIRST <&3; sleep 3 ) &
HOLDER=$!
SHOTS=0
LIVE=0
BAD_SHOTS=0
LAST=$BEFORE
while kill -0 $CLIENT 2>/dev/null && [ $SHOTS -lt 400 ]; do
    cat "$STATUS" >s13.shot.txt
    R=$(sed -n 's/^received=//p' s13.shot.txt)
    V=$(sed -n 's/^voted=//p' s13.shot.txt)
    Q=$(sed -n 's/^sequenced=//p' s13.shot.txt)
    J=$(sed -n 's/^rejected=//p' s13.shot.txt)
    SHOTS=$((SHOTS + 1))
    # In one picture: every request received was rejected or sequenced, at most one of the sequenced
    # ones is not yet voted, and nothing went backwards since the picture before.
    if [ "$R" -eq "$((Q + J))" ] && [ "$((Q - V))" -ge 0 ] && [ "$((Q - V))" -le 1 ] && [ "$R" -ge "$LAST" ]; then
        [ "$R" -gt "$BEFORE" ] && [ "$R" -lt "$((BEFORE + N3 + 2))" ] && LIVE=$((LIVE + 1))
    else
        BAD_SHOTS=$((BAD_SHOTS + 1))
        echo "  inconsistent picture: received=$R sequenced=$Q rejected=$J voted=$V, received before=$LAST"
    fi
    LAST=$R
done
wait $CLIENT
RC3=$?
wait $HOLDER
grep -v '^progress' s13.client.3.log
check "client exit status 0" [ "$RC3" -eq 0 ]
expect_client s13.client.3.log $N3
check "$SHOTS pictures were taken while the client ran, $LIVE of them in the middle of its run" [ "$LIVE" -ge 3 ]
check "every picture was consistent and none went backwards ($BAD_SHOTS bad)" [ "$BAD_SHOTS" -eq 0 ]
SENT=$((SENT + N3 + 2))
expect_dstat received $SENT
expect_dstat faults_detected 0
expect_dstat mode TRIPLEX
cat "$STATUS" >s13.status.last.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s13.status.last.txt
check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
check "the device is gone with the proxy" sh -c "! test -e /dev/tmr/$SERVICE"

echo "== S13: a fault with -r off =="
start_proxy s13.proxy.off.log -r off || finish S13
expect_dstat restart off
VICTIM=$(dstat replica.0.pid)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.0.state DOWN
grep -E '^(mode|replica\.[0-9]\.(state|gen|pid))=' "$STATUS" | tr '\n' ' '
echo
expect_dstat mode DUPLEX
expect_dstat replica.0.state DOWN
expect_dstat replica.0.gen 1
expect_dstat replica.0.pid 0
expect_replica 1 HEALTHY 1
expect_replica 2 HEALTHY 1
expect_dstat faults_detected 1
expect_dstat faults_masked 1
expect_dstat restarts 0
expect_dstat starts 3

echo "== S13: a second group has its own device =="
./tmr_proxy other ./counter_svc >s13.proxy.other.log 2>&1 &
OTHER=$!
wait_until 100 test -e /dev/name/local/other || bad "the second proxy did not attach its name"
ls /dev/tmr
check "group=other in /dev/tmr/other/status" grep -q '^group=other$' /dev/tmr/other/status
check "it is TRIPLEX with its own three replicas, while the first group is DUPLEX" \
    sh -c "grep -q '^mode=TRIPLEX\$' /dev/tmr/other/status && grep -q '^replica.0.name=other.r0.g1\$' /dev/tmr/other/status && grep -q '^mode=DUPLEX\$' $STATUS"
kill -TERM $OTHER
wait $OTHER
check "the second group's device is gone with its proxy, the first is still there" \
    sh -c "! test -e /dev/tmr/other && test -e $STATUS"
cat "$STATUS" >s13.status.off.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s13.status.off.txt
expect_states DOWN HEALTHY HEALTHY
finish S13
