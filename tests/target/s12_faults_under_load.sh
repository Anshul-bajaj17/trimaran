#!/bin/sh
# S12 (PLAN.md 7.2 and 3.2): faults and resyncs under continuous load from
# several clients. This is the direct test that no request is lost and none
# is applied twice.
#
# Part 1, the service with its state (ADD), behind a proxy run with its
# defaults. Three clients at priorities 8, 10 and 12 send ADD requests
# without a pause until they are told to stop. Each keeps to a field of its
# own in the total (counter_client -u), so every reply must show exactly the
# number of that client's own requests so far: a request that was lost or
# applied twice shows in the client's very next reply, whatever the other
# two are doing. Meanwhile one fault after another is injected, each only
# when the group is TRIPLEX again: slot 0, 1, 2 in turn, and in turn a crash
# (SIGKILL), a replica that stops answering (SIGSTOP) and a flipped bit in
# the state (SIGUSR2). Every (slot, kind) pair comes round.
# Passes when
#   - every client: every request correct, 0 wrong, 0 errors
#   - every fault was masked, and the replica came back with the state
#     (restarts and resyncs_completed equal the number of faults)
#   - the group's total, and the total each of the three replicas holds,
#     read from the replica itself, equal the sum of what the clients had
#     acknowledged
#
# Part 2, the same with a state of 65,536 bytes, the largest the state
# contract allows (the total and 65,528 bytes worked out from it, so that
# every request changes all of them), and nine faults.
#
# Part 3, the service without state (MIX), behind a proxy run with
# -r stateless: the same loop with crashes and stops. This is the
# restart-under-load run of stage 3, which had no script in the repository.
#
# S12_FAULTS sets the number of faults in parts 1 and 3 (default 27),
# S12_BIG_FAULTS in part 2 (default 9).
cd "$(dirname "$0")" || exit 2
. ./lib.sh

FAULTS=${S12_FAULTS:-27}
BIG_FAULTS=${S12_BIG_FAULTS:-9}

# fault_loop <count> <kinds...>: inject <count> faults one at a time. Fault i goes to slot i mod 3 and is of
# kind (i / 3) mod the number of kinds, so every pair of slot and kind comes round. Each fault waits for the
# group to be TRIPLEX, and then for the replica to be back. Sets DONE to the number injected and N_<kind>.
fault_loop() {
    fl_count=$1
    shift
    DONE=0
    N_kill=0
    N_stop=0
    N_flip=0
    while [ $DONE -lt "$fl_count" ]; do
        if ! wait_until 100 dstat_is mode TRIPLEX; then
            bad "the group was not TRIPLEX before fault $((DONE + 1)): mode=$(dstat mode)"
            return 1
        fi
        fl_slot=$((DONE % 3))
        fl_k=$(((DONE / 3) % $#))
        eval "fl_kind=\${$((fl_k + 1))}"
        inject "$fl_kind" "$fl_slot"
        DONE=$((DONE + 1))
        eval "N_$fl_kind=\$((N_$fl_kind + 1))"
        if ! wait_until 100 dstat_is restarts $DONE; then
            bad "fault $DONE ($fl_kind in slot $fl_slot): the replica did not come back (restarts=$(dstat restarts) mode=$(dstat mode))"
            return 1
        fi
    done
    wait_until 100 dstat_is mode TRIPLEX
    return 0
}

kill_leftovers

# with_state <tag> <faults> [proxy options...] [-- service options...]
# The service with its state, three clients, and one fault after another.
with_state() {
    TAG=$1
    COUNT=$2
    shift 2
    start_proxy s12.proxy$TAG.log "$@" || finish S12
    PIDS=
    for C in 0 1 2; do
        ./counter_client -p $((8 + 2 * C)) -u $((20 * C)):20 $SERVICE 0 >s12.client$TAG.$C.log 2>&1 &
        PIDS="$PIDS $!"
    done
    wait_until 100 sh -c "grep -q '^progress' s12.client$TAG.0.log && grep -q '^progress' s12.client$TAG.1.log && grep -q '^progress' s12.client$TAG.2.log" \
        || bad "the three clients did not all get going"
    fault_loop "$COUNT" kill stop flip
    kill -TERM $PIDS 2>/dev/null
    ALL_RC=0
    for P in $PIDS; do
        wait "$P" || ALL_RC=1
    done

    SUM=0
    for C in 0 1 2; do
        echo "-- client $C (priority $((8 + 2 * C)), field $((20 * C)):20) --"
        grep -v '^progress' s12.client$TAG.$C.log
        expect_client_clean s12.client$TAG.$C.log
        A=$(client_acked s12.client$TAG.$C.log)
        SUM=$((SUM + ${A:-0}))
    done
    check "every client exit status 0" [ "$ALL_RC" -eq 0 ]
    echo "-- $DONE faults injected: $N_kill crashes, $N_stop stops, $N_flip flipped bits --"
    grep -E '^(mode|received|voted|no_majority|refused|faults_detected|faults_masked|detect_crash|detect_timeout|detect_mismatch|starts|restarts|starts_failed|resyncs_completed|resyncs_aborted|snapshot_mismatch|replica\.[0-9]\.(state|gen))=' "$STATUS" | tr '\n' ' '
    echo
    check "all $COUNT faults were injected" [ "$DONE" -eq "$COUNT" ]
    expect_dstat mode TRIPLEX
    expect_dstat faults_detected "$DONE"
    expect_dstat faults_masked "$DONE"
    expect_dstat detect_crash "$N_kill"
    expect_dstat detect_timeout "$N_stop"
    expect_dstat detect_mismatch "$N_flip"
    expect_dstat restarts "$DONE"
    expect_dstat resyncs_completed "$DONE"
    expect_dstat resyncs_aborted 0
    expect_dstat snapshot_mismatch 0
    expect_dstat starts_failed 0
    expect_dstat no_majority 0
    expect_dstat refused 0
    check "every request received was answered by a vote (received=$(dstat received) voted=$(dstat voted))" \
        [ "$(dstat received)" = "$(dstat voted)" ]
    expect_svc_count 3 "three counter_svc processes are running"
    expect_totals "$SUM"
    cat "$STATUS" >s12.status$TAG.txt
    stop_proxy
    echo "$STATS"
    expect_snapshot_is_stats s12.status$TAG.txt
    check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
}

echo "== S12: $FAULTS faults (crash, stop, flipped state bit) under load from three clients; the service keeps state =="
with_state "" "$FAULTS"

echo "== S12: $BIG_FAULTS faults under load from three clients; the state is 65,536 bytes, the largest the contract allows =="
with_state .big "$BIG_FAULTS" -- -p 65528
check "the state that was copied was 65,536 bytes each time" \
    [ "$(grep -c '^tmr_proxy: resync completed: slot=[0-2] gen=[0-9]* bytes=65536 ' "$PLOG")" -eq "$BIG_FAULTS" ]

echo "== S12: $FAULTS faults (crash, stop) under load from one client; the service is used without state =="
start_proxy s12.proxy.x.log -r stateless || finish S12
./counter_client -x $SERVICE 0 >s12.client.x.log 2>&1 &
CLIENT=$!
wait_until 100 grep -q '^progress' s12.client.x.log || bad "the client did not get going"
fault_loop "$FAULTS" kill stop
kill -TERM $CLIENT 2>/dev/null
wait $CLIENT
CLIENT_RC=$?
grep -v '^progress' s12.client.x.log
check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client_clean s12.client.x.log
echo "-- $DONE faults injected: $N_kill crashes, $N_stop stops --"
grep -E '^(mode|received|voted|no_majority|refused|faults_detected|faults_masked|detect_crash|detect_timeout|starts|restarts|starts_failed|replica\.[0-9]\.(state|gen))=' "$STATUS" | tr '\n' ' '
echo
check "all $FAULTS faults were injected" [ "$DONE" -eq "$FAULTS" ]
expect_dstat mode TRIPLEX
expect_dstat faults_detected "$DONE"
expect_dstat faults_masked "$DONE"
expect_dstat detect_crash "$N_kill"
expect_dstat detect_timeout "$N_stop"
expect_dstat restarts "$DONE"
expect_dstat starts_failed 0
expect_dstat no_majority 0
expect_dstat refused 0
check "every request received was answered by a vote (received=$(dstat received) voted=$(dstat voted))" \
    [ "$(dstat received)" = "$(dstat voted)" ]
expect_svc_count 3 "three counter_svc processes are running"
cat "$STATUS" >s12.status.x.txt
stop_proxy
echo "$STATS"
expect_snapshot_is_stats s12.status.x.txt
finish S12
