#!/bin/sh
# S23: the state scrub (PLAN.md 3.5, stage 6). Added on 25 November 2026.
#
# With -s <n> the proxy compares the states of its three replicas every n
# requests: it closes intake, waits until no request is open (the same cut
# and drain as a resync), asks each replica for the digest of its state
# (DIGEST, answered by libtmr_replica) and votes on the three digests. A
# replica whose digest differs from the two others' is taken out, replaced
# and resynced, before its state has shown in any answer.
#
#   part 1  a bit of one replica's state flips while a client sends requests
#           whose answers do not depend on the state (MIX). Once for each
#           slot. No answer ever differs; only the scrub can find it
#   part 2  no faults, three clients without a pause, a scrub after every
#           request: a scrub that looked while a request was in flight would
#           see three states that differ and take out a healthy replica
#   part 3  a slow request, longer than the resync deadline, with a scrub
#           due (-d 6000 -R 500): the scrub waits for it and is charged
#           nothing for it
#   part 4  faults of a replica inside DIGEST: it never answers, it exits,
#           it gives the digest of a state with a wrong bit
#   part 5  two replicas with different wrong states: no two digests agree
#   part 6  no scrub where the state cannot be compared: a service without
#           the state contract, and a service under -r off
#   part 7  a request that arrives during a scrub: every replica takes
#           300 ms over DIGEST, and a client sends meanwhile (-d 2000, so
#           that nothing in this part can be late)
# S23_ONLY=<part>,... runs single parts.
# Passes when
#   - part 1: the fault is found by the scrub (detect_scrub=1) and by nothing
#     else: no mismatch in a vote, no suspect, no crash, no timeout. It is
#     masked, the replica is replaced and resynced, the group is TRIPLEX,
#     both clients have every request correct, and all three replicas hold
#     the total the clients were given. The fault is an event in slog2
#   - part 2: every request correct, no fault, every scrub that was started
#     was completed, and the totals equal what the clients acknowledged
#   - part 3: the slow request is answered, the scrub is completed after it,
#     and no replica is taken out
#   - part 4: the replica is taken out as for any missed deadline, death or
#     wrong state, masked, replaced and resynced; the client sees nothing
#   - part 5: the group is in SAFE_STOP, the client has no wrong answer, and
#     every request it sent afterwards was refused
#   - part 6: no scrub is started, and the client sees nothing
#   - part 7: while the status device shows the scrub waiting for the
#     digests, pidin shows the client SEND-blocked on the proxy and the proxy's count
#     of received messages does not move; afterwards every request of the
#     client is correct
cd "$(dirname "$0")" || exit 2
. ./lib.sh

EVERY=50

# scrubs_done <n>: for wait_until: at least n scrubs have been completed
scrubs_done() {
    [ "$(dstat scrubs_completed)" -ge "$1" ] 2>/dev/null
}

# expect_route <mismatch> <crash> <timeout> <scrub>: how the faults were found
expect_route() {
    expect_stat detect_mismatch "$1"
    expect_stat detect_crash "$2"
    expect_stat detect_timeout "$3"
    expect_stat detect_scrub "$4"
}

# only <part>: true if that part is to be run
only() {
    [ -z "$S23_ONLY" ] && return 0
    case ",$S23_ONLY," in
    *",$1,"*) return 0 ;;
    esac
    return 1
}

kill_leftovers

for SLOT in 0 1 2; do
    only 1 || continue
    echo "== S23 part 1: a bit of the state flips in slot $SLOT, and no answer depends on it =="
    start_proxy s23.proxy.1.$SLOT.log -s $EVERY || finish S23
    expect_dstat scrub_every $EVERY
    ./counter_client $SERVICE 120 >s23.client.a.$SLOT.log 2>&1
    expect_client s23.client.a.$SLOT.log 120
    ./counter_client -x -w 2000 $SERVICE 2000 >s23.client.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q '^progress 500$' s23.client.$SLOT.log || bad "the client did not reach request 500"
    VICTIM=$(dstat replica.$SLOT.pid)
    inject flip $SLOT
    wait_client "$CLIENT" 600
    grep -v '^progress' s23.client.$SLOT.log
    expect_client s23.client.$SLOT.log 2000
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
    expect_replica $SLOT HEALTHY 2
    check "the replica that held the wrong total (pid $VICTIM) is gone" sh -c "! kill -0 $VICTIM"
    # Read before anything asks for the total: no answer has depended on the state since the flip.
    expect_dstat detect_scrub 1
    expect_dstat detect_mismatch 0
    expect_dstat suspects 0
    expect_dstat faults_masked 1
    expect_dstat resyncs_completed 1
    ./counter_client $SERVICE 300 >s23.client.b.$SLOT.log 2>&1
    expect_client s23.client.b.$SLOT.log 300
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s23.client.b.$SLOT.log)"
    # The log may still hold lines of proxies that have ended; this proxy's lines carry its pid.
    slog2info -b tmr_proxy 2>&1 | grep " tmr_proxy\.$PROXY " >s23.slog.$SLOT.log
    check "slog2 has the fault as an event of code 1, found by the scrub" \
        grep -Eq " 1 +fault: slot=$SLOT gen=1 pid=$VICTIM kind=scrub_digest seq=[0-9]+ .*masked=yes" s23.slog.$SLOT.log
    stop_proxy
    proxy_events
    expect_log "the replica flipped the bit" "^counter_svc: counter.r$SLOT.g1 flipped a bit of its total\$"
    expect_log "the scrub found it" "^tmr_proxy: fault: slot=$SLOT gen=1 .*kind=scrub_digest .*masked=yes mode=DUPLEX\$"
    expect_log "the scrub says whose digest differed" "^tmr_proxy: scrub: seq=[0-9]* slot=$SLOT holds digest=[0-9a-f]{16}; slots [0-2] and [0-2] hold digest=[0-9a-f]{16}"
    expect_log "the resync was completed" "^tmr_proxy: resync completed: slot=$SLOT gen=2 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_route 0 0 0 1
    expect_stat suspects 0
    expect_stat restarts 1
    expect_stat resyncs_completed 1
    expect_stat snapshot_mismatch 0
    expect_stat no_majority 0
    expect_stat refused 0
    expect_stat scrubs_aborted 0
    expect_stat scrub_mismatch 0
    check "scrubs were started and every one was completed (started=$(pstat scrubs_started) completed=$(pstat scrubs_completed))" \
        [ "$(pstat scrubs_started)" -ge 10 -a "$(pstat scrubs_started)" = "$(pstat scrubs_completed)" ]
done

only 2 && {
echo "== S23 part 2: no faults, three clients, a scrub after every request =="
N=3000
start_proxy s23.proxy.2.log -s 1 || finish S23
PIDS=
for C in 1 2 3; do
    ./counter_client -s $SERVICE $N >s23.load.$C.log 2>&1 &
    PIDS="$PIDS $!"
done
for PID in $PIDS; do
    wait_client "$PID" 1200
done
SUM=0
for C in 1 2 3; do
    expect_client s23.load.$C.log $N
    SUM=$((SUM + $(client_acked s23.load.$C.log)))
done
expect_totals "$SUM"
stop_proxy
proxy_events
expect_stat faults_detected 0
expect_stat suspects 0
expect_stat no_majority 0
expect_stat refused 0
expect_stat scrubs_aborted 0
expect_stat scrub_mismatch 0
check "at least $N scrubs were started, and every one was completed (started=$(pstat scrubs_started) completed=$(pstat scrubs_completed))" \
    [ "$(pstat scrubs_started)" -ge $N -a "$(pstat scrubs_started)" = "$(pstat scrubs_completed)" ]
expect_states HEALTHY HEALTHY HEALTHY
}

only 3 && {
echo "== S23 part 3: a request that takes longer than the resync deadline, with a scrub due =="
start_proxy s23.proxy.3.log -d 6000 -R 500 -s 1 || finish S23
./counter_client -N 3000 $SERVICE >s23.nap.log 2>&1 &
NAPPER=$!
if wait_until 50 dstat_is resync_step scrub_drain; then
    sleep 1.5
    check "one and a half seconds on, three times the resync deadline, the scrub still waits for the slow request" \
        dstat_is resync_step scrub_drain
    check "the slow request is still in flight" reply_blocked "$NAPPER"
else
    bad "the status device never showed the scrub at its drain (resync_step=$(dstat resync_step))"
fi
wait_client "$NAPPER" 100
check "the slow request was answered: $(cat s23.nap.log)" grep -q '^nap=3000 total=' s23.nap.log
wait_until 30 scrubs_done 1 || bad "the scrub was not completed after the slow request (scrubs_completed=$(dstat scrubs_completed))"
expect_dstat mode TRIPLEX
./counter_client $SERVICE 50 >s23.client.3.log 2>&1
expect_client s23.client.3.log 50
stop_proxy
proxy_events
expect_stat faults_detected 0
expect_stat scrubs_aborted 0
expect_states HEALTHY HEALTHY HEALTHY
}

# digest_fault <case> <fault of slot 1's first replica> <mismatch> <crash> <timeout> <scrub> <kind in the log>
digest_fault() {
    echo "== S23 part 4: slot 1 inside DIGEST: $1 =="
    start_proxy s23.proxy.4.$1.log -R 300 -s 20 -- -f ".r1.g1:$2" || return
    ./counter_client -w 2000 $SERVICE 600 >s23.client.4.$1.log 2>&1
    expect_client s23.client.4.$1.log 600
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
    expect_replica 1 HEALTHY 2
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s23.client.4.$1.log)"
    stop_proxy
    proxy_events
    expect_log "the fault is logged with its kind" "^tmr_proxy: fault: slot=1 gen=1 .*kind=$7.*masked=yes mode=DUPLEX\$"
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_route "$3" "$4" "$5" "$6"
    expect_stat resyncs_completed 1
    expect_stat no_majority 0
    expect_stat refused 0
    expect_stat mode TRIPLEX
}
only 4 && {
digest_fault hang "hangget:1" 0 0 1 0 "digest_timeout"
digest_fault exit "exitget:1" 0 1 0 0 "(digest_send_error|died)"
digest_fault wrong "badget:1" 0 0 0 1 "scrub_digest"
}

only 5 && {
echo "== S23 part 5: two replicas hold different wrong states =="
start_proxy s23.proxy.5.log -s $EVERY || finish S23
./counter_client $SERVICE 120 >s23.client.5a.log 2>&1
expect_client s23.client.5a.log 120
./counter_client -x -w 2000 $SERVICE 1000 >s23.client.5.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 300$' s23.client.5.log || bad "the client did not reach request 300"
# Stopped between two requests, so that both flips are in before the next scrub looks.
hold_client "$CLIENT"
inject flip 0
inject flip 1
sleep 0.2
release_client "$CLIENT"
wait_client "$CLIENT" 600
grep -v '^progress' s23.client.5.log
client_counts s23.client.5.log
check "the client: no wrong answer, and the requests after the scrub were refused (requests=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" \
    [ "$C_WRONG" = 0 -a "$C_ERRORS" -gt 0 -a "$((C_CORRECT + C_ERRORS))" = "$C_SENT" ]
expect_dstat mode SAFE_STOP
check "every request that failed at the client was one the proxy refused (errors=$C_ERRORS refused=$(dstat refused))" \
    [ "$C_ERRORS" = "$(dstat refused)" ]
stop_proxy
proxy_events
expect_log "the scrub says that no two agree" "^tmr_proxy: scrub: seq=[0-9]* no two replicas hold the same state"
expect_stat mode SAFE_STOP
expect_stat detect_mismatch 0
expect_stat no_majority 0
expect_stat resyncs_completed 0
}

only 6 && {
echo "== S23 part 6: nothing to compare: no state contract; -r off =="
start_proxy s23.proxy.6a.log -s 10 -- -C || finish S23
expect_dstat state_contract no
./counter_client $SERVICE 200 >s23.client.6a.log 2>&1
expect_client s23.client.6a.log 200
stop_proxy
expect_stat scrubs_started 0
expect_stat faults_detected 0
start_proxy s23.proxy.6b.log -s 10 -r off || finish S23
./counter_client $SERVICE 200 >s23.client.6b.log 2>&1
expect_client s23.client.6b.log 200
stop_proxy
expect_stat scrubs_started 0
expect_stat faults_detected 0
}

only 7 && {
echo "== S23 part 7: a request that arrives during a scrub waits, and is served afterwards =="
# The request deadline is set long, so that a request which a defective proxy takes during the scrub is
# not also late behind the digests: what this part must see is the intake itself.
start_proxy s23.proxy.7.log -s 6 -d 2000 -R 3000 -- -f :slowget:0:300 || finish S23
./counter_client -w 20000 $SERVICE 40 >s23.client.7.log 2>&1 &
CLIENT=$!
SEEN=0
ENDED=0
AFTER=0
LOOKS=0
while [ $LOOKS -lt 400 ] && running "$CLIENT" && [ $SEEN -lt 3 ]; do
    LOOKS=$((LOOKS + 1))
    PIC=$(cat "$STATUS" 2>/dev/null)
    if [ "$(echo "$PIC" | sed -n 's/^resync_step=//p')" = scrub_digest ]; then
        R0=$(echo "$PIC" | sed -n 's/^received=//p')
        sleep 0.1
        PIC=$(cat "$STATUS" 2>/dev/null)
        if [ "$(echo "$PIC" | sed -n 's/^resync_step=//p')" = scrub_digest ]; then
            # What the client is blocked on is looked at with pidin, and the scrub may end meanwhile: then the client is served and is not SEND-blocked, rightly. The look counts
            # only if the scrub is still at its digests after it, and nothing was received in between. And
            # the client's last request sets off a scrub too, when the client has ended, and then there is
            # nobody to be blocked.
            HOW=$(pidin -p "$CLIENT" -F '%J %B' 2>/dev/null | sed -n 2p)
            PIC2=$(cat "$STATUS" 2>/dev/null)
            if [ -z "$HOW" ] && ! running "$CLIENT"; then
                # The scrub that its last request set off: the client has ended and has nothing to send.
                AFTER=$((AFTER + 1))
                echo "-- a scrub after the client's last request (received $(echo "$PIC2" | sed -n 's/^received=//p')); the client has ended, and that look is not counted"
            elif [ "$(echo "$PIC2" | sed -n 's/^resync_step=//p')" = scrub_digest ]; then
                SEEN=$((SEEN + 1))
                R1=$(echo "$PIC2" | sed -n 's/^received=//p')
                check "scrub $SEEN seen waiting for the digests, before the look at the client and after it: pidin shows the client waiting to be received by the proxy" \
                    sh -c "echo '$HOW' | grep -q '^SEND  *$PROXY '"
                check "scrub $SEEN: the proxy took no request meanwhile (received $R0, then $R1)" [ "$R0" = "$R1" ]
            else
                ENDED=$((ENDED + 1))
                echo "-- a scrub ended while the client was looked at ($HOW); that look is not counted"
            fi
            wait_until 20 dstat_is resync_step idle
        fi
    else
        sleep 0.02
    fi
done
check "three scrubs were seen at their digests (seen $SEEN in $LOOKS looks; $ENDED more ended while the client was looked at, $AFTER came after the client's last request; the client is $(running "$CLIENT" && echo still running || echo done))" [ "$SEEN" -eq 3 ]
wait_client "$CLIENT" 600
expect_client s23.client.7.log 40
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s23.client.7.log)"
stop_proxy
proxy_events
expect_stat faults_detected 0
expect_stat scrubs_aborted 0
check "every scrub that was started was completed (started=$(pstat scrubs_started) completed=$(pstat scrubs_completed))" \
    [ "$(pstat scrubs_started)" -ge 3 -a "$(pstat scrubs_started)" = "$(pstat scrubs_completed)" ]
}
finish S23
