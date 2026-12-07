#!/bin/sh
# S18: faults at random moments. Added in stage 4.
#
# Every other test puts its fault where it wants it. This one does not
# choose: while three clients send ADD requests without a pause, it injects
# a crash (SIGKILL), a stop (SIGSTOP) or a flipped state bit (SIGUSR2) into
# a slot picked at random, after a pause picked at random, eight times
# over, whatever the group is doing at that moment. One pause in twelve is
# no pause at all, one in twelve is up to 20 ms and the rest are between
# 150 and 450 ms, so that faults come singly, in quick succession and at
# once. They therefore land in
# replicas that are being started or resynced, in the two that a resync
# copies from, and on top of each other. About half the rounds end in
# SAFE_STOP; that is a right outcome for two faults at once.
#
# So the test cannot say where a round must end. It checks what must hold
# wherever it ends:
#   - the proxy is still running, has logged no "fatal", and ends with
#     exit status 0 when it is stopped
#   - no client saw a wrong answer
#   - every request a client saw fail was refused by the proxy: the
#     clients' errors add up to the proxy's refused + no_majority
#   - every message the proxy received was answered
#   - the group has come to rest in TRIPLEX, in SAFE_STOP, or in DUPLEX
#     with the third slot FAILED
#   - if it is not in SAFE_STOP: no client saw an error, and the total held
#     by every replica that votes equals the sum of what the clients had
#     acknowledged
#   - if it is in SAFE_STOP: at most one replica votes, and a client that
#     comes now is refused. Nobody is given an answer from the replica that
#     is left, but what it holds is what an operator would start again
#     from, so it is checked against what the clients were acknowledged. It
#     may differ from that in two ways, and in no other:
#       requests that were in flight when the second replica was lost. The
#         one that is left had applied them, and their clients were told EIO
#         (PLAN 6.3, point 12). There are at most no_majority of them, and
#         each shows as one request more in its client's field of the total
#       bit flips this test itself put into that replica when nothing could
#         find them any more: no request reaches a replica in SAFE_STOP. The
#         replica prints a line for each, so the test knows how many
#     The replica is read after a SIGCONT: this test may have stopped it
#     too, and nothing has been sent to it since.
#
# A round that ends in SAFE_STOP after two faults in quick succession has
# tested no resync, and a run made only of such rounds would have tested
# none at all. So the run as a whole must do more than not fail: at least
# S18_MIN_TRIPLEX rounds (default: three in ten of S18_ROUNDS) must have
# completed a resync and ended in TRIPLEX. About half the rounds do, so the
# run goes on past S18_ROUNDS, up to three times as many rounds, until
# enough have; if not enough have by then, the run fails.
#
# Each round has a seed, printed with the faults it led to, so a round can
# be run again with S18_SEED=<n> S18_ROUNDS=1 (the minimum is then 0). The
# faults are then the same; where they land in time is not, because nothing
# here is timed. S18_ROUNDS (default 10) rounds, seeds S18_SEED (default 1)
# upwards, S18_FAULTS (default 8) faults in each.
ROUNDS=${S18_ROUNDS:-10}
SEED0=${S18_SEED:-1}
FAULTS=${S18_FAULTS:-8}
MIN_TRIPLEX=${S18_MIN_TRIPLEX:-$((ROUNDS * 3 / 10))}
MAX_ROUNDS=$((ROUNDS * 3))
TMR_TEST_LIMIT=${TMR_TEST_LIMIT:-$((300 + MAX_ROUNDS * 60))}
cd "$(dirname "$0")" || exit 2
. ./lib.sh

# survivor_holds_acked: for a round that ended in SAFE_STOP. Uses VOTING and SUM of the round.
survivor_holds_acked() {
    sv_slot=$(echo $VOTING)
    if [ -z "$sv_slot" ]; then
        echo "-- no replica is left, so nothing holds the state"
        return
    fi
    sv_pid=$(dstat "replica.$sv_slot.pid")
    sv_name=$(dstat "replica.$sv_slot.name")
    [ "${sv_pid:-0}" -gt 0 ] && kill -CONT "$sv_pid" 2>/dev/null
    sv_total=$(replica_total "$sv_slot")
    if [ -z "$sv_total" ]; then
        bad "the replica that is left ($sv_name, pid $sv_pid) did not say what it holds"
        return
    fi
    sv_flips=$(grep -c "^counter_svc: $sv_name flipped a bit of its total" "$PLOG")
    sv_nm=$(dstat no_majority)
    sv_bit=$((1 << (3 + sv_slot)))
    sv_diff=$((sv_total - SUM))
    # total = acknowledged sum + requests in flight (one more in a client's field each) + m bits, where
    # each flip added or took away the bit: m is one of -flips, -flips + 2, ..., flips.
    sv_fit=
    sv_m=$((0 - sv_flips))
    while [ "$sv_m" -le "$sv_flips" ]; do
        sv_r=$((sv_diff - sv_m * sv_bit))
        if [ "$sv_r" -ge 0 ] && [ $((sv_r >> 60)) -eq 0 ]; then
            sv_e=$(((sv_r & 1048575) + ((sv_r >> 20) & 1048575) + ((sv_r >> 40) & 1048575)))
            [ "$sv_e" -le "$sv_nm" ] && sv_fit="$sv_e requests more than were acknowledged, of at most $sv_nm that were in flight when the group stopped (no_majority=$sv_nm)"
        fi
        sv_m=$((sv_m + 2))
    done
    if [ -n "$sv_fit" ]; then
        ok "the replica that is left ($sv_name) holds $sv_total; the clients were acknowledged $SUM: $sv_fit; bit flips this test put into it that nothing could find: $sv_flips"
    else
        bad "the replica that is left ($sv_name) holds $sv_total and the clients were acknowledged $SUM: the difference of $sv_diff is not explained by the $sv_nm requests that were in flight when the group stopped and the $sv_flips bit flips (bit value $sv_bit) this test put into that replica"
    fi
}

# at_rest: the group has stopped changing
at_rest() {
    ar_pic=$(cat "$STATUS" 2>/dev/null)
    echo "$ar_pic" | grep -q '^resync_step=idle$' || return 1
    case $(echo "$ar_pic" | sed -n 's/^mode=//p') in
    TRIPLEX) return 0 ;;
    SAFE_STOP) ! echo "$ar_pic" | grep -q -E '^replica\.[0-2]\.state=(RESTARTING|RESYNCING|FAULTY|SUSPECT)$' ;;
    DUPLEX) echo "$ar_pic" | grep -q '^replica\.[0-2]\.state=FAILED$' \
        && ! echo "$ar_pic" | grep -q -E '^replica\.[0-2]\.state=(RESTARTING|RESYNCING|FAULTY|SUSPECT)$' ;;
    *) return 1 ;;
    esac
}

kill_leftovers
N_TRIPLEX=0
N_SAFE_STOP=0
N_DUPLEX=0
N_RESYNCED=0  # rounds that completed a resync and ended in TRIPLEX
ALL_RESYNCS=0 # resyncs completed over all rounds
R=0
while [ $R -lt "$ROUNDS" ] || { [ $N_RESYNCED -lt "$MIN_TRIPLEX" ] && [ $R -lt "$MAX_ROUNDS" ]; }; do
    SEED=$((SEED0 + R))
    R=$((R + 1))
    RANDOM=$SEED
    if [ $R -le "$ROUNDS" ]; then
        echo "== S18 round $R of $ROUNDS, seed $SEED =="
    else
        echo "== S18 round $R, seed $SEED: one more, because only $N_RESYNCED of the $MIN_TRIPLEX rounds wanted have completed a resync and ended in TRIPLEX =="
    fi
    start_proxy s18.proxy.$SEED.log || finish S18
    PIDS=
    for C in 0 1 2; do
        ./counter_client -p $((8 + 2 * C)) -u $((20 * C)):20 $SERVICE 0 >s18.client.$SEED.$C.log 2>&1 &
        PIDS="$PIDS $!"
    done
    wait_until 100 sh -c "grep -q '^progress' s18.client.$SEED.0.log && grep -q '^progress' s18.client.$SEED.1.log && grep -q '^progress' s18.client.$SEED.2.log" \
        || bad "the three clients did not all get going"

    PLAN=
    F=0
    while [ $F -lt "$FAULTS" ]; do
        F=$((F + 1))
        case $((RANDOM % 12)) in
        0) MS=0 ;;
        1) MS=$((RANDOM % 21)) ;;
        *) MS=$((150 + RANDOM % 301)) ;;
        esac
        SLOT=$((RANDOM % 3))
        case $((RANDOM % 3)) in
        0) KIND=kill ;;
        1) KIND=stop ;;
        *) KIND=flip ;;
        esac
        [ $MS -gt 0 ] && sleep "$(printf '0.%03d' $MS)"
        if inject $KIND $SLOT 2>/dev/null; then
            PLAN="$PLAN $MS:$SLOT:$KIND"
        else
            PLAN="$PLAN $MS:$SLOT:none"
        fi
    done
    echo "-- faults (pause in ms : slot : kind; none = the slot had no process): $PLAN"
    # At rest, and still at rest half a second later with the clients running: a fault that was injected
    # last and has not been found yet is found by their next requests.
    RESTED=0
    TRY=0
    while [ $TRY -lt 20 ] && [ $RESTED -eq 0 ]; do
        TRY=$((TRY + 1))
        wait_until 150 at_rest || break
        sleep 0.5
        at_rest && RESTED=1
    done
    [ $RESTED -eq 1 ] || bad "the group did not come to rest (mode=$(dstat mode) resync_step=$(dstat resync_step) states: $(dstat replica.0.state) $(dstat replica.1.state) $(dstat replica.2.state))"
    kill -TERM $PIDS 2>/dev/null
    for P in $PIDS; do
        wait_client "$P" 100
    done
    wait_until 20 proxy_idle || bad "the proxy still has a request open after the clients have stopped"

    MODE=$(dstat mode)
    ERRORS=0
    WRONG=0
    SENT=0
    SUM=0
    for C in 0 1 2; do
        client_counts s18.client.$SEED.$C.log
        ERRORS=$((ERRORS + ${C_ERRORS:-0}))
        WRONG=$((WRONG + ${C_WRONG:-1}))
        SENT=$((SENT + ${C_SENT:-0}))
        A=$(client_acked s18.client.$SEED.$C.log)
        SUM=$((SUM + ${A:-0}))
    done
    VOTING=
    for S in 0 1 2; do
        case $(dstat replica.$S.state) in
        HEALTHY) VOTING="$VOTING $S" ;;
        esac
    done
    echo "-- at rest: mode=$MODE voting slots:${VOTING:- none}; clients sent $SENT, errors $ERRORS, wrong $WRONG; proxy: faults_detected=$(dstat faults_detected) restarts=$(dstat restarts) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted) snapshot_mismatch=$(dstat snapshot_mismatch) starts_failed=$(dstat starts_failed) no_majority=$(dstat no_majority) refused=$(dstat refused)"
    check "the proxy is running" kill -0 "$PROXY"
    check "no client saw a wrong answer ($SENT requests)" [ "$WRONG" -eq 0 ]
    check "every request a client saw fail was refused by the proxy ($ERRORS)" \
        [ "$ERRORS" -eq $(($(dstat refused) + $(dstat no_majority))) ]
    check "every message the proxy received was answered" proxy_idle
    RESYNCS=$(dstat resyncs_completed)
    ALL_RESYNCS=$((ALL_RESYNCS + ${RESYNCS:-0}))
    case $MODE in
    SAFE_STOP)
        N_SAFE_STOP=$((N_SAFE_STOP + 1))
        if [ "$(echo $VOTING | wc -w)" -le 1 ]; then
            ok "in SAFE_STOP at most one replica votes"
            LATE=$(bounded 100 ./counter_client -g $SERVICE 2>&1)
            check "a client that comes now is refused ($(echo "$LATE" | head -1))" \
                sh -c "echo '$LATE' | grep -q 'cannot read the total: Input/output error'"
            survivor_holds_acked
        else
            bad "in SAFE_STOP more than one replica votes:$VOTING"
        fi
        ;;
    TRIPLEX | DUPLEX)
        if [ "$MODE" = TRIPLEX ]; then
            N_TRIPLEX=$((N_TRIPLEX + 1))
            [ "${RESYNCS:-0}" -gt 0 ] && N_RESYNCED=$((N_RESYNCED + 1))
        else
            N_DUPLEX=$((N_DUPLEX + 1))
        fi
        check "no client saw an error" [ "$ERRORS" -eq 0 ]
        check "no request was refused" [ "$(dstat refused)" -eq 0 -a "$(dstat no_majority)" -eq 0 ]
        expect_totals "$SUM" "$VOTING"
        ;;
    *)
        bad "the group is at rest in mode $MODE"
        ;;
    esac
    stop_proxy
    echo "$STATS"
    check "the proxy logged no fatal error" sh -c "! grep -q '^tmr_proxy: fatal' $PLOG"
    check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
    [ "$fail" -ne 0 ] && grep -E '^tmr_proxy: (fault|start failed|failed|fatal|resync aborted|snapshot mismatch|no majority)' "$PLOG" | head -40
    kill_leftovers
done
echo "-- $R rounds: $N_TRIPLEX ended in TRIPLEX, $N_DUPLEX in DUPLEX with a slot FAILED, $N_SAFE_STOP in SAFE_STOP; $ALL_RESYNCS resyncs were completed over all rounds"
if [ $N_RESYNCED -ge "$MIN_TRIPLEX" ]; then
    ok "$N_RESYNCED rounds completed a resync and ended in TRIPLEX; at least $MIN_TRIPLEX were wanted"
else
    bad "only $N_RESYNCED of $R rounds completed a resync and ended in TRIPLEX; at least $MIN_TRIPLEX were wanted. Too little was tested"
fi
finish S18
