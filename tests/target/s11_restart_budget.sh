#!/bin/sh
# S11 (PLAN.md 7.2): a replica that fails at every start is marked FAILED
# when its restart budget is used up, and the group continues in DUPLEX.
#
# The service is used without state (MIX) and the proxy runs with
# -r stateless. A test option of counter_svc makes the later generations of
# one slot fail at their start; the first generation is spared, so the group
# forms, and the test then kills that first generation.
#
#   1  Every later generation exits before it registers its name. Five
#      starts (the default budget), each logged by the proxy as kind=died.
#   2  Every later generation hangs before it registers its name. Found by
#      the start deadline (-t 300), and the proxy must kill each one.
#   3  A budget of two (-n 2).
#   4  Two starts fail and the third succeeds: the replica is back and the
#      group is TRIPLEX. The budget is whole again only when the new replica
#      has given a right answer, not when it is promoted.
#   4b A replica that comes up every time and gives a wrong answer to its
#      first request every time. Each of its starts ends in a promotion, so
#      a budget that a promotion refills would never run out. Since stage 4
#      the budget is given back only by a replica that has agreed with the
#      decided answer of a request; this slot must end FAILED after five
#      starts. Run for the service without state and with it (resync).
#   5  The group cannot form at all: the program does not exist, or every
#      replica exits at its start. The proxy must give up, exit with an error
#      and leave nothing behind; it never attaches the service name.
#   6  The name a new replica is to register is already held by a process
#      the proxy did not start. The proxy must not take that process for
#      its replica: the start counts as failed and the next generation is
#      used. Then the case this comes from: a proxy is killed and its replicas
#      are left running (the proxy does not stop them; PLAN section 11), and a
#      second proxy is started beside them.
#
# In parts 2 to 4 a client of ten requests runs before the fault, so that
# the first generation has proved itself and the budget is whole when the
# test begins to count.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
KILL_AT=500
AFTER=300
kill_leftovers

echo "== S11: every restart of slot 1 exits at its start; a client runs meanwhile =="
start_proxy s11.proxy.exit.log -r stateless -- -f ".r1.:exit:1" || finish S11
./counter_client -x -w 1000 $SERVICE $N >s11.client.exit.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q "^progress $KILL_AT\$" s11.client.exit.log || bad "client did not reach request $KILL_AT"
VICTIM=$(dstat replica.1.pid)
kill -KILL "$VICTIM"
echo "-- sent SIGKILL to pid $VICTIM (slot 1); the client's last line then: '$(last_progress s11.client.exit.log)' --"
wait $CLIENT
CLIENT_RC=$?
wait_until 50 dstat_is replica.1.state FAILED
grep -v '^progress' s11.client.exit.log
check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s11.client.exit.log $N
echo "-- the group, from the status device --"
grep -E '^(mode|replica\.[0-9]\.(state|gen|pid|attempts))=' "$STATUS" | tr '\n' ' '
echo
expect_dstat mode DUPLEX
expect_dstat replica.1.state FAILED
expect_dstat replica.1.gen 6
expect_dstat replica.1.pid 0
expect_dstat replica.1.attempts 5
expect_replica 0 HEALTHY 1
expect_replica 2 HEALTHY 1
expect_dstat faults_detected 1
expect_dstat faults_masked 1
expect_dstat starts 8
expect_dstat starts_failed 5
expect_dstat restarts 0
expect_dstat replicas_failed 1
expect_dstat no_majority 0
expect_dstat refused 0
check "five starts failed, each because the process died (generations 2 to 6)" \
    [ "$(grep -c '^tmr_proxy: start failed: slot=1 gen=[2-6] .* kind=died ' "$PLOG")" -eq 5 ]
check "each of the five generations did start and exit (the service's own lines)" \
    [ "$(grep -c "^counter_svc: $SERVICE.r1.g[2-6] exiting at start\$" "$PLOG")" -eq 5 ]
check "the proxy gave up on slot 1 after five starts" \
    grep -q '^tmr_proxy: failed: slot=1 gen=6 gave up after 5 starts in a row .* state=FAILED mode=DUPLEX$' "$PLOG"
expect_svc_count 2 "two counter_svc processes are running"
expect_slot_gone 1
# The group goes on with two: a second client, answered by slots 0 and 2 alone.
A0=$(dstat replica.0.agreed); A1=$(dstat replica.1.agreed); A2=$(dstat replica.2.agreed)
./counter_client -x $SERVICE $AFTER >s11.client.exit.after.log 2>&1
AFTER_RC=$?
grep -v '^progress' s11.client.exit.after.log
check "second client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s11.client.exit.after.log $AFTER
B0=$(dstat replica.0.agreed); B1=$(dstat replica.1.agreed); B2=$(dstat replica.2.agreed)
check "the group continued in DUPLEX: slots 0 and 2 answered all $((AFTER + 2)) requests, slot 1 none (+$((B0 - A0)) +$((B1 - A1)) +$((B2 - A2)))" \
    [ "$((B0 - A0))" -eq "$((AFTER + 2))" -a "$((B1 - A1))" -eq 0 -a "$((B2 - A2))" -eq "$((AFTER + 2))" ]
expect_dstat mode DUPLEX
expect_dstat starts 8
cat "$STATUS" >s11.status.exit.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s11.status.exit.txt
expect_states HEALTHY FAILED HEALTHY
check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]

echo "== S11: every restart of slot 2 hangs before it registers its name; start deadline 300 ms =="
start_proxy s11.proxy.stall.log -r stateless -t 300 -- -f ".r2.:stall:1" || finish S11
expect_dstat replica.2.attempts 1
./counter_client -x $SERVICE 10 >s11.client.stall.pre.log 2>&1
expect_client s11.client.stall.pre.log 10
expect_dstat replica.2.attempts 0
VICTIM=$(dstat replica.2.pid)
kill -KILL "$VICTIM"
wait_until 100 dstat_is replica.2.state FAILED
expect_dstat mode DUPLEX
expect_dstat replica.2.state FAILED
expect_dstat replica.2.gen 6
expect_dstat replica.2.pid 0
expect_dstat starts_failed 5
expect_dstat restarts 0
expect_dstat replicas_failed 1
check "five starts failed, each at the start deadline (generations 2 to 6)" \
    [ "$(grep -c '^tmr_proxy: start failed: slot=2 gen=[2-6] .* kind=start_timeout ' "$PLOG")" -eq 5 ]
check "each of the five hung processes was killed by the proxy (six ended by signal 9, the first by the test)" \
    [ "$(grep -c '^tmr_proxy: replica slot=2 pid=[0-9]* ended by signal 9$' "$PLOG")" -eq 6 ]
expect_svc_count 2 "no hung process is left: two counter_svc processes are running"
expect_slot_gone 2
./counter_client -x $SERVICE $AFTER >s11.client.stall.log 2>&1
AFTER_RC=$?
grep -v '^progress' s11.client.stall.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s11.client.stall.log $AFTER
cat "$STATUS" >s11.status.stall.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s11.status.stall.txt
expect_states HEALTHY HEALTHY FAILED

echo "== S11: a restart budget of two (-n 2) =="
start_proxy s11.proxy.n2.log -r stateless -n 2 -- -f ".r0.:exit:1" || finish S11
./counter_client -x $SERVICE 10 >s11.client.n2.pre.log 2>&1
expect_client s11.client.n2.pre.log 10
VICTIM=$(dstat replica.0.pid)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.0.state FAILED
expect_dstat restart_budget 2
expect_dstat replica.0.state FAILED
expect_dstat replica.0.gen 3
expect_dstat replica.0.attempts 2
expect_dstat starts_failed 2
expect_dstat starts 5
expect_dstat mode DUPLEX
expect_slot_gone 0
cat "$STATUS" >s11.status.n2.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s11.status.n2.txt
expect_states FAILED HEALTHY HEALTHY

echo "== S11: generations 2 and 3 of slot 1 exit at their start, generation 4 comes up =="
start_proxy s11.proxy.recover.log -r stateless -- -f ".r1.g2:exit:0" -f ".r1.g3:exit:0" || finish S11
./counter_client -x $SERVICE 10 >s11.client.recover.pre.log 2>&1
expect_client s11.client.recover.pre.log 10
VICTIM=$(dstat replica.1.pid)
kill -KILL "$VICTIM"
wait_until 50 dstat_is replica.1.gen 4
wait_until 50 dstat_is mode TRIPLEX
expect_dstat mode TRIPLEX
expect_replica 1 HEALTHY 4
# Three starts since the slot last gave a right answer. The promotion does not give them back.
expect_dstat replica.1.attempts 3
expect_dstat starts_failed 2
expect_dstat restarts 1
expect_dstat replicas_failed 0
expect_dstat starts 6
expect_svc_count 3 "three counter_svc processes are running"
./counter_client -x $SERVICE $AFTER >s11.client.recover.log 2>&1
AFTER_RC=$?
grep -v '^progress' s11.client.recover.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s11.client.recover.log $AFTER
expect_dstat replica.1.agreed $((AFTER + 2 + 12))
# Generation 4 has agreed with a decided answer: the budget is whole again.
expect_dstat replica.1.attempts 0
cat "$STATUS" >s11.status.recover.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s11.status.recover.txt
expect_states HEALTHY HEALTHY HEALTHY

# first_request_fails <tag> <client option or ""> <resyncs expected> [proxy options...]
# Every generation of slot 1 corrupts its reply to the first request it handles that changes or mixes
# anything. Generation 1 answers a GET rightly first, so that one has proved itself; every later
# generation is promoted and then gives a wrong answer at once.
#
# That GET is sent here, before the client, and the script waits until the proxy has given slot 1 its
# budget back for it. The client's own first message is a GET as well, but it was not enough: the budget
# is given back when a request is closed, which is when the third replica has answered too, and only to a
# replica that is HEALTHY at that moment. If the third replica is two requests behind, the GET is closed
# after the wrong answer to the ADD has put slot 1 under suspicion, generation 1 goes with its first
# start still counted, and the slot is given up one generation earlier. That happened in one run of the
# suite on 24 November (PLAN.md 6.3.2); the count below is exact only when it cannot.
first_request_fails() {
    frf_tag=$1
    frf_opt=$2
    frf_resyncs=$3
    shift 3
    start_proxy "s11.proxy.$frf_tag.log" "$@" -- -f ".r1.:corrupt:1" || finish S11
    ./counter_client -g $SERVICE >/dev/null 2>&1
    wait_until 50 dstat_is replica.1.attempts 0 \
        || bad "generation 1 of slot 1 was not given its budget back by a right answer (attempts=$(dstat replica.1.attempts))"
    ./counter_client $frf_opt -w 1000 $SERVICE $N >"s11.client.$frf_tag.log" 2>&1
    frf_rc=$?
    wait_until 50 dstat_is replica.1.state FAILED
    grep -v '^progress' "s11.client.$frf_tag.log"
    check "client exit status 0" [ "$frf_rc" -eq 0 ]
    expect_client "s11.client.$frf_tag.log" $N
    expect_dstat mode DUPLEX
    expect_dstat replica.1.state FAILED
    expect_dstat replica.1.gen 6
    expect_dstat replica.1.attempts 5
    expect_dstat starts 8
    expect_dstat restarts 5
    expect_dstat starts_failed 0
    expect_dstat replicas_failed 1
    expect_dstat faults_detected 6
    expect_dstat faults_masked 6
    expect_dstat detect_mismatch 6
    expect_dstat resyncs_completed "$frf_resyncs"
    expect_dstat no_majority 0
    expect_dstat refused 0
    check "six generations of slot 1 each gave one wrong answer and were taken out" \
        [ "$(grep -c '^tmr_proxy: fault: slot=1 gen=[1-6] .*kind=mismatch .*masked=yes' "$PLOG")" -eq 6 ]
    check "the proxy gave up on slot 1 after five starts" \
        grep -q '^tmr_proxy: failed: slot=1 gen=6 gave up after 5 starts in a row .* state=FAILED mode=DUPLEX$' "$PLOG"
    expect_svc_count 2 "two counter_svc processes are running"
    expect_slot_gone 1
    cat "$STATUS" >"s11.status.$frf_tag.txt"
    stop_proxy
    proxy_events | grep -v '^tmr_proxy: \(resync: \|starting: \)'
    expect_snapshot_is_stats "s11.status.$frf_tag.txt"
    expect_states HEALTHY FAILED HEALTHY
}

echo "== S11: every generation of slot 1 gives a wrong answer to its first request; service without state =="
first_request_fails firstreq.stateless -x 0 -r stateless

echo "== S11: the same for the service with its state; every new generation is resynced first =="
first_request_fails firstreq.resync "" 5

# run_unformable <log> <tmr_proxy arguments...>: a proxy whose group cannot form must end by itself
run_unformable() {
    PLOG=$1
    shift
    ./tmr_proxy "$@" >"$PLOG" 2>&1 &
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
    echo "-- $(grep -c '^tmr_proxy: starting: ' "$PLOG") starts ordered, $(grep -c '^tmr_proxy: start failed: ' "$PLOG") failed; the first failure and the end of the proxy's log: --"
    grep '^tmr_proxy: start failed: ' "$PLOG" | head -1
    grep -E '^tmr_proxy: (failed|fatal): ' "$PLOG"
    check "the proxy ended with an error (exit status $PROXY_RC)" [ "$PROXY_RC" = 1 ]
    check "it said why: the group cannot form" grep -q '^tmr_proxy: fatal: replica slot=[0-2] did not start in 5 attempts; the group cannot form$' "$PLOG"
    check "it never attached the service name" sh -c "! grep -q '^tmr_proxy: serving ' $PLOG && ! test -e /dev/name/local/$SERVICE"
    expect_svc_count 0 "it left no replica behind"
    check "its status device is gone" sh -c "! test -e $STATUS"
}

echo "== S11: the group cannot form: the replica program does not exist =="
run_unformable s11.proxy.noprog.log -r stateless $SERVICE ./no_such_program
check "every start failed at the spawn (spawn_error)" \
    [ "$(grep -c '^tmr_proxy: start failed: slot=[0-2] gen=[1-5] pid=0 kind=spawn_error ' "$PLOG")" -ge 5 ]

echo "== S11: the group cannot form: every replica exits at its start =="
run_unformable s11.proxy.allexit.log $SERVICE ./counter_svc -f ":exit:0"
check "starts failed because the process died" \
    [ "$(grep -c '^tmr_proxy: start failed: slot=[0-2] gen=[1-5] .* kind=died ' "$PLOG")" -ge 5 ]

echo "== S11: the name of slot 1's first replica is already held by a process the proxy did not start =="
# The proxy's own first replica for slot 1 hangs at its start, so it neither registers the name nor dies:
# the only thing that answers to the name is the stranger.
# The stranger is a bare service (-B): it answers whoever sends, so a proxy that took it for its replica
# would be answered, and its total would show it.
./counter_svc -B $SERVICE.r1.g1 >s11.stranger.log 2>&1 &
STRANGER=$!
wait_until 50 test -e /dev/name/local/$SERVICE.r1.g1 || bad "the stranger did not register its name"
start_proxy s11.proxy.taken.log -- -f ".r1.g1:stall:0" || finish S11
expect_dstat mode TRIPLEX
expect_replica 0 HEALTHY 1
expect_replica 1 HEALTHY 2
expect_replica 2 HEALTHY 1
expect_dstat starts 4
expect_dstat starts_failed 1
expect_dstat restarts 0
OWN=$(dstat replica.1.pid)
check "the proxy saw that the name belonged to another process (pid $STRANGER) and did not connect to it" \
    grep -q "^tmr_proxy: replica slot=1 gen=1 pid=[0-9]*: the name $SERVICE.r1.g1 belongs to another process (pid $STRANGER)\$" "$PLOG"
check "that start counted as failed" grep -q '^tmr_proxy: start failed: slot=1 gen=1 .* kind=no_connection ' "$PLOG"
check "the proxy's own hung replica was killed" grep -q '^tmr_proxy: replica slot=1 pid=[0-9]* ended by signal 9$' "$PLOG"
check "slot 1 is a child of the proxy (pid $OWN, parent $PROXY), not the stranger" \
    sh -c "[ $OWN != $STRANGER ] && pidin -p $OWN -F '%e' | sed 1d | grep -q '^ *$PROXY *\$'"
./counter_client $SERVICE $AFTER >s11.client.taken.log 2>&1
AFTER_RC=$?
grep -v '^progress' s11.client.taken.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s11.client.taken.log $AFTER
GROUP_TOTAL=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
STRANGER_TOTAL=$(./counter_client -g $SERVICE.r1.g1 | sed -n 's/^total=//p')
check "the stranger was never sent a request: its total is 0, the group's is $GROUP_TOTAL" \
    [ "$STRANGER_TOTAL" = 0 -a "$GROUP_TOTAL" -gt 0 ]
stop_proxy
proxy_events
kill -KILL $STRANGER
wait $STRANGER 2>/dev/null

echo "== S11: a proxy is killed; a second one is started while the first one's replicas are still running =="
start_proxy s11.proxy.first.log || finish S11
./counter_client $SERVICE 100 >s11.client.first.log 2>&1
expect_client s11.client.first.log 100
OLD_TOTAL=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
OLD_PID=$(dstat replica.0.pid)
kill -KILL $PROXY
wait $PROXY 2>/dev/null
wait_until 50 sh -c "! test -e $STATUS"
check "after the kill of the first proxy: its three replicas are left, holding a total of $OLD_TOTAL" \
    [ "$(svc_processes)" -eq 3 -a "$OLD_TOTAL" -gt 0 ]
start_proxy s11.proxy.second.log || finish S11
expect_dstat mode TRIPLEX
for S in 0 1 2; do
    expect_replica $S HEALTHY 2
    P=$(dstat replica.$S.pid)
    check "slot $S is a child of the second proxy (pid $P, parent $PROXY)" \
        sh -c "pidin -p $P -F '%e' | sed 1d | grep -q '^ *$PROXY *\$'"
done
expect_dstat starts 6
expect_dstat starts_failed 3
expect_dstat restarts 0
./counter_client $SERVICE $AFTER >s11.client.second.log 2>&1
AFTER_RC=$?
grep -v '^progress' s11.client.second.log
check "client exit status 0" [ "$AFTER_RC" -eq 0 ]
expect_client s11.client.second.log $AFTER
check "the second group started from a total of 0, not from what the old replicas hold" \
    grep -q ' first_total=0 ' s11.client.second.log
# An old replica cannot be asked: it answers only the process that started it, and that is gone. It says
# what it holds on SIGUSR1, on its standard output, which is still the first proxy's log.
kill -USR1 "$OLD_PID"
wait_until 30 grep -q "^counter_svc: $SERVICE.r0.g1 holds total=" s11.proxy.first.log
check "the old replicas were not touched: one of them (pid $OLD_PID) still holds $OLD_TOTAL" \
    [ "$(sed -n "s/^counter_svc: $SERVICE.r0.g1 holds total=//p" s11.proxy.first.log | tail -1)" = "$OLD_TOTAL" ]
check "an old replica answers nobody now: a GET sent to $SERVICE.r0.g1 is refused with EPERM" \
    sh -c "./counter_client -g $SERVICE.r0.g1 2>&1 | grep -q 'cannot read the total: Operation not permitted'"
expect_dstat faults_detected 0
stop_proxy
proxy_events
check "after the second proxy has gone: the old replicas are left; stopping them is left to the operator" \
    [ "$(svc_processes)" -eq 3 ]
kill_leftovers

echo "== S11: a group that is asked nothing: a resync that passed its check does not give the budget back =="
# The budget is given back by a right answer to a request, not by a promotion and not by a state that was
# copied and checked (PLAN 2.6). So in a group that receives no requests, a slot whose replica is killed
# again and again is resynced five times, and the sixth kill finds the budget used up. That is the rule
# as it was approved; this part states its consequence so that it is not found by surprise (review of
# stage 4, finding F8).
start_proxy s11.proxy.quiet.log || finish S11
./counter_client $SERVICE 10 >s11.client.quiet.log 2>&1
expect_client s11.client.quiet.log 10
expect_dstat replica.1.attempts 0
K=0
while [ $K -lt 5 ]; do
    K=$((K + 1))
    inject kill 1
    wait_until 100 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = $K ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]" \
        || bad "kill $K: the replica did not come back (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed))"
done
expect_replica 1 HEALTHY 6
expect_dstat replica.1.attempts 5
expect_dstat resyncs_completed 5
expect_dstat resyncs_aborted 0
expect_dstat starts_failed 0
inject kill 1
wait_until 100 dstat_is replica.1.state FAILED || bad "after the sixth kill slot 1 is $(dstat replica.1.state), expected FAILED"
expect_dstat mode DUPLEX
expect_dstat replicas_failed 1
expect_dstat resyncs_completed 5
./counter_client $SERVICE 10 >s11.client.quiet.2.log 2>&1
expect_client s11.client.quiet.2.log 10
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s11.client.quiet.2.log)" "0 2"
stop_proxy
proxy_events
expect_log "the slot was given up at its sixth start in a row" \
    "^tmr_proxy: failed: slot=1 gen=6 gave up after 5 starts in a row without a right answer state=FAILED mode=DUPLEX\$"
expect_stat faults_detected 6
expect_stat faults_masked 6
expect_stat restarts 5
finish S11
