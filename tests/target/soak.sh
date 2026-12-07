#!/bin/sh
# The fault-free soak (PLAN.md section 6, stage 7; 14.3): at least 100,000 requests through the proxy
# with no fault injected. From the build host: make soak
#
# Passes when every request of every client was answered correctly and the proxy took no replica out,
# held none under suspicion, missed no deadline, refused nothing and found no difference in a scrub:
# no healthy replica was ever taken for a faulty one.
#
#   part 1  one client, SOAK_REQUESTS ADD requests (default 100000), the proxy's defaults.
#   part 2  three clients at priorities 5, 15 and 30 at the same time, SOAK_REQUESTS / 2 each, each in
#           a field of its own in the total (so a request that is lost or applied twice shows in that
#           client's next reply), with the state scrub on, every SOAK_SCRUB requests (default 100).
#
# Counts and pass/fail only; nothing is timed. It is not part of run_all.sh: it is long, and it tests
# nothing the suite does not, only for longer.
N=${SOAK_REQUESTS:-100000}
SCRUB=${SOAK_SCRUB:-100}
TMR_TEST_LIMIT=${TMR_TEST_LIMIT:-3600}
cd "$(dirname "$0")" || exit 2
. ./lib.sh

# quiet <messages sent>: each client sends, besides its requests, one GET and one request with an unknown op
# (S2 counts them the same way), and expect_totals sends one GET.
# After stop_proxy: the statistics of a run in which nothing went wrong.
quiet() {
    expect_stat mode TRIPLEX
    for q_k in faults_detected faults_masked detect_crash detect_timeout detect_mismatch detect_scrub suspects \
        no_majority refused rejected restarts starts_failed replicas_failed resyncs_started scrubs_aborted \
        scrub_mismatch unblock_ignored; do
        expect_stat "$q_k" 0
    done
    expect_stat starts 3
    expect_stat received "$1"
    expect_stat voted "$1"
    expect_states HEALTHY HEALTHY HEALTHY
    check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
    check "the proxy's log has no fault, suspect or fatal line" \
        sh -c "! grep -E -q '^tmr_proxy: (fault|suspect|no majority|start failed|failed|fatal|resync aborted|snapshot mismatch)' $PLOG"
}

# agreed_all <n>: before stop_proxy. Every replica gave the decided answer to every request.
agreed_all() {
    for aa_s in 0 1 2; do
        expect_dstat "replica.$aa_s.agreed" "$1"
        expect_replica "$aa_s" HEALTHY 1
    done
}

echo "== soak part 1: one client, $N requests, no faults, the proxy's defaults =="
kill_leftovers
start_proxy soak1.proxy.log || finish SOAK
./counter_client $SERVICE "$N" >soak1.client.log 2>&1
C_RC=$?
grep -v '^progress' soak1.client.log
check "client exit status 0" [ "$C_RC" -eq 0 ]
expect_client soak1.client.log "$N"
expect_totals "$(client_acked soak1.client.log)"
# the client's N requests, its GET and its request with an unknown op, and the GET of expect_totals
agreed_all $((N + 3))
stop_proxy
echo "$STATS"
quiet $((N + 3))
expect_stat scrubs_started 0

M=$((N / 2))
echo "== soak part 2: three clients at priorities 5, 15 and 30 at once, $M requests each, a scrub every $SCRUB requests, no faults =="
kill_leftovers
start_proxy soak2.proxy.log -s "$SCRUB" || finish SOAK
PIDS=
I=0
for P in 5 15 30; do
    ./counter_client -p $P -u $((I * 20)):20 $SERVICE "$M" >soak2.client.$P.log 2>&1 &
    PIDS="$PIDS $!"
    I=$((I + 1))
done
ALL_RC=0
for PID in $PIDS; do
    wait "$PID" || ALL_RC=1
done
SUM=0
for P in 5 15 30; do
    echo "-- client at priority $P --"
    grep -v '^progress' soak2.client.$P.log
    expect_client soak2.client.$P.log "$M"
    SUM=$((SUM + $(client_acked soak2.client.$P.log)))
done
check "every client exit status 0" [ "$ALL_RC" -eq 0 ]
expect_totals "$SUM"
SENT=$((3 * (M + 2) + 1))
agreed_all "$SENT"
expect_dstat scrub_every "$SCRUB"
stop_proxy
echo "$STATS"
quiet "$SENT"
check "scrubs were made: at least one for every $SCRUB requests but the last (scrubs_started=$(pstat scrubs_started))" \
    [ "$(pstat scrubs_started)" -ge $((SENT / SCRUB - 1)) ]
check "every scrub that was started was completed (scrubs_completed=$(pstat scrubs_completed))" \
    [ "$(pstat scrubs_started)" = "$(pstat scrubs_completed)" ]
finish SOAK
