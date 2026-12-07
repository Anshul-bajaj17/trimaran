#!/bin/sh
# S33: the proxy is killed at random moments, under load, mixed with faults in the replicas. Added after the
# review of tmr_proxy -k (PLAN.md 6.17.4 answer 4, 6.17.5 point 8).
#
# S30 and S31 put the proxy's death where they want it. This test does not choose. Three clients send ADD
# requests without a pause, each to a field of its own in the total (counter_client -u, with -K: a client
# whose proxy dies opens the name again and goes on). Meanwhile the script, which is the launcher here,
# does S33_STEPS things in a round, each after a pause picked at random (none, up to 20 ms, or 150 to
# 450 ms):
#     5 in 10   kills the proxy (SIGKILL) and starts it again after 0 to 300 ms
#     2 in 10   kills a replica (SIGKILL), slot picked at random
#     2 in 10   flips a bit of a replica's state (SIGUSR2), slot picked at random
#     1 in 10   kills a replica and, 0 to 50 ms later, the proxy
# After a fault in a replica it waits, one time in two, until the group has repaired it; the other time it
# goes straight on, and what comes next is then a proxy kill, so the proxy dies with a replica missing,
# being started or being given the state. Two replica faults are never put on top of each other: what two
# faults at once do is S18's subject, and S7's.
#
# In three rounds of four one replica is slow: it waits 2 ms before it applies a request (counter_svc's
# "lag"; the slot is the seed modulo 4, and with 3 none is slow). In one round of three (the seed modulo
# 3 is 2) every replica answers 1 ms late: it has applied the request and has not answered it ("tardy").
# With either a request is on its way at almost every moment, and with the second a proxy that is killed
# often leaves a request that every replica applied and no client was answered for: the one request for
# which a client must accept either outcome, and for which the comparison allows one more.
#
# Neither leaves the survivors different when the next proxy reads them. So each round ends with one step
# that is not random: the clients are held, a bit is flipped in the state of one replica
# (the slot is the seed modulo 3), and the proxy is killed with nothing on its way. The next proxy finds
# two that agree and one that differs, must take the state of the two, and the comparison is made before
# a client sends again. The planted defect d47 takes the state of the first survivor instead, and is
# caught here in the round whose slot is 0.
#
# What must hold, whatever the moments were:
#   - no client is ever given a wrong answer. With -K a client accepts, for the one request that got no
#     answer because its proxy died, that it was applied or that it was not, and nothing else
#   - after every take-back the state equals what the clients were told. The script holds the clients
#     (counter_client -H: each stops between two requests and prints its field as the answers have told
#     it), reads the total from the group and from each of the three replicas, which must all be the
#     same, and compares each client's field in it with what that client says. They must be equal; for a
#     client whose last request got no answer, and only for that one request, the state may be one ahead
#   - a proxy that is started after a kill takes the state over, or begins in SAFE_STOP. SAFE_STOP is a
#     right outcome in one case only, and the test looks at the proxy's log for it: a replica fault had
#     not been repaired when the proxy died, two survivors answered, the digests they gave differ, and
#     the reason is no_majority. Two survivors that gave the same digest must be taken over (the planted
#     defect d48 refuses them). A round that reaches SAFE_STOP ends there: the record says so, and a
#     client that comes is refused
#   - no proxy logs a fatal error, and the last one ends with status 0 on SIGTERM
#
# A run in which few take-backs completed would have tested little. The run fails unless at least
# S33_MIN_TAKEBACKS (default: twice S33_ROUNDS) take-backs were completed and compared; it goes on past
# S33_ROUNDS, up to three times as many rounds, until there are enough. It also counts the take-overs that
# had to choose, two of three survivors against one that differed, and fails unless there were at least
# S33_MIN_CHOSE (default: half of S33_ROUNDS); the step at the end of a round makes one.
#
# Each round has a seed, printed with what it led to. S33_SEED=<n> S33_ROUNDS=1 S33_MIN_TAKEBACKS=0 runs
# one round again: what is drawn is then the same (every number of a round is drawn before the round
# begins); where the steps land in time is not, because nothing here is timed. A fault in a replica that
# was drawn for a moment at which another has not been repaired becomes a proxy kill. S33_ROUNDS (default 6) rounds, seeds S33_SEED (default 1) upwards, S33_STEPS (default 8) steps.
ROUNDS=${S33_ROUNDS:-6}
SEED0=${S33_SEED:-1}
STEPS=${S33_STEPS:-8}
MIN_TAKEBACKS=${S33_MIN_TAKEBACKS:-$((ROUNDS * 2))}
MIN_CHOSE=${S33_MIN_CHOSE:-$((ROUNDS / 2))}
MAX_ROUNDS=$((ROUNDS * 3))
TMR_TEST_LIMIT=${TMR_TEST_LIMIT:-$((300 + MAX_ROUNDS * 120))}
cd "$(dirname "$0")" || exit 2
. ./lib.sh

if ! policy_in_force; then
    echo "== S33: no security policy is in force on this target: tmr_proxy -k does not start here (S32), and nothing of S33 can be checked =="
    echo "   $(./policy_probe id 2>&1)"
    [ -n "${S33_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    finish S33
fi

HOLD=$PWD/s33.hold
BITS=20
MASK=1048575

pause_ms() {
    [ "$1" -gt 0 ] && sleep "$(printf '%d.%03d' $(($1 / 1000)) $(($1 % 1000)))"
}

held_count() {
    grep -c '^counter_client: held ' "$1" 2>/dev/null
}

all_held() {
    for ah_c in 0 1 2; do
        [ "$(held_count s33.client.$SEED.$ah_c.log)" -gt "$(eval echo \$HELD$ah_c)" ] || return 1
    done
    return 0
}

# hold_clients <when>: every client stops between two requests and says what it was told
hold_clients() {
    for hc_c in 0 1 2; do
        eval "HELD$hc_c=$(held_count s33.client.$SEED.$hc_c.log)"
    done
    : >"$HOLD"
    if ! wait_until 150 all_held; then
        bad "$1: the three clients did not all stop between two requests"
        rm -f "$HOLD"
        return 1
    fi
    wait_until 50 proxy_idle || bad "$1: the proxy still has a request open with every client held"
    return 0
}

# compare_now <when>: with the clients held, compares the state with what each of them was told
compare_now() {
    ct_total=$(./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p')
    if [ -z "$ct_total" ]; then
        bad "$1: the group did not say what it holds"
        return 1
    fi
    expect_totals "$ct_total"
    for ct_c in 0 1 2; do
        ct_line=$(grep '^counter_client: held ' s33.client.$SEED.$ct_c.log | tail -1)
        ct_told=$(echo "$ct_line" | sed -n 's/.* field=\([0-9]*\) .*/\1/p')
        ct_doubt=$(echo "$ct_line" | sed -n 's/.* in_doubt=\([01]\) .*/\1/p')
        ct_holds=$(((ct_total >> (BITS * ct_c)) & MASK))
        if [ "$ct_holds" = "$ct_told" ]; then
            ok "$1: client $ct_c was told $ct_told and the state holds $ct_holds$([ "$ct_doubt" = 1 ] && echo " (its request without an answer was not applied)")"
        elif [ "$ct_doubt" = 1 ] && [ "$ct_holds" = "$((ct_told + 1))" ]; then
            ok "$1: client $ct_c was told $ct_told and the state holds $ct_holds: one more, its one request that got no answer"
            N_DOUBT_APPLIED=$((N_DOUBT_APPLIED + 1))
        else
            bad "$1: client $ct_c was told $ct_told (request without an answer: ${ct_doubt:-?}) and the state holds $ct_holds (total $ct_total)"
        fi
    done
    return 0
}

# compare_told <when>: holds the clients, compares, and lets them go on
compare_told() {
    hold_clients "$1" || return 1
    compare_now "$1"
    ct_rc=$?
    rm -f "$HOLD"
    return $ct_rc
}

# why: the proxy's last lines about faults, in one line, for a failure that must explain itself where only
# the failing line is kept (the mutation test's transcript)
why() {
    grep -E '^tmr_proxy: (fault|keep|takeover|no majority|snapshot|resync aborted|start failed|failed|fatal|replica .* ended)' "$PLOG" | tail -8 | cut -c12-150 | tr '\n' '/'
}

repaired() {
    [ "$(dstat mode)" = TRIPLEX ] && [ "$(dstat resync_step)" = idle ] && [ "$(dstat resyncs_completed)" -gt "$RESYNCS_BEFORE" ]
}

# replica_fault <kind> <slot>: returns 1 if the slot had no process
replica_fault() {
    RESYNCS_BEFORE=$(dstat resyncs_completed)
    inject "$1" "$2" 2>/dev/null || return 1
    PENDING=1
    return 0
}

# proxy_kill <ms> [held]: kills the proxy, starts the next one after <ms>, and looks at how it began. With
# "held" the clients are held already and stay so. Sets OVER=1 if the round is over.
proxy_kill() {
    pk_pending=$PENDING
    kill_proxy
    pause_ms "$1"
    NPROXY=$((NPROXY + 1))
    if ! start_keep s33.proxy.$SEED.$NPROXY.log $SVC_OPTS; then
        OVER=1
        return
    fi
    LOGS="$LOGS s33.proxy.$SEED.$NPROXY.log"
    if [ "$(dstat mode)" = SAFE_STOP ]; then
        grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
        # Right only if two survivors answered and what they hold differs (the review's addendum, open
        # finding 2): a replica fault had not been repaired, and one of the two that were left had applied
        # the request that was on its way and the other had not.
        pk_reason=$(dstat keep_reason)
        pk_digests=$(sed -n 's/^tmr_proxy: takeover: survivor slot=[0-2] gen=[0-9]* pid=[0-9]* digest=\([0-9a-f]*\)$/\1/p' "$PLOG")
        pk_n=$(echo "$pk_digests" | grep -c .)
        pk_kinds=$(echo "$pk_digests" | sort -u | grep -c .)
        if [ "$pk_pending" -ne 1 ]; then
            bad "proxy $NPROXY begins in SAFE_STOP, reason $pk_reason, and its predecessor was killed with three healthy replicas"
        elif [ "$pk_n" -eq 2 ] && [ "$pk_kinds" -eq 1 ]; then
            bad "a proxy began in SAFE_STOP and its two survivors had given the same digest: proxy $NPROXY, reason $pk_reason, digest $(echo $pk_digests | cut -d' ' -f1)"
        elif [ "$pk_n" -eq 2 ] && [ "$pk_kinds" -eq 2 ] && [ "$pk_reason" = no_majority ]; then
            ok "proxy $NPROXY begins in SAFE_STOP, reason no_majority: a replica fault had not been repaired when its predecessor was killed, and the two survivors gave digests that differ ($(echo $pk_digests))"
        else
            bad "proxy $NPROXY begins in SAFE_STOP, reason $pk_reason, with $pk_n survivors that answered ($(echo $pk_digests)): not the one case in which that is right; the proxy's last lines: $(why)"
        fi
        expect_record phase SAFE_STOP
        pk_out=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1)
        case $pk_out in
        *"failed: Input/output error"*) ok "a request is refused with EIO" ;;
        *) bad "a request was not refused with EIO: $pk_out" ;;
        esac
        N_SAFE_STOP=$((N_SAFE_STOP + 1))
        OVER=1
        return
    fi
    pk_line=$(grep '^tmr_proxy: takeover: verdict=' "$PLOG" | tail -1)
    if grep -q '^tmr_proxy: takeover completed: mode=TRIPLEX ' "$PLOG" && [ "$(dstat mode)" = TRIPLEX ]; then
        ok "proxy $NPROXY took the state over: ${pk_line#tmr_proxy: takeover: }"
    else
        bad "proxy $NPROXY serves and has not completed a take-over (mode=$(dstat mode)): $(grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | tail -3 | tr '\n' ' ')"
        OVER=1
        return
    fi
    case $pk_line in
    *"agree="[0-2],[0-2]" of survivors=3") CHOSE=$((CHOSE + 1)) ;;
    *" of survivors=2") FROM_TWO=$((FROM_TWO + 1)) ;;
    esac
    PENDING=0
    if [ "${2:-}" = held ]; then
        compare_now "after take-back $NPROXY"
    else
        compare_told "after take-back $NPROXY"
    fi
    if [ $? -eq 0 ]; then
        TAKEBACKS=$((TAKEBACKS + 1))
        ROUND_TAKEBACKS=$((ROUND_TAKEBACKS + 1))
    fi
}

kill_leftovers
rm -f "$HOLD"
TAKEBACKS=0
CHOSE=0    # take-overs that had three survivors of which one differed, and took the state of the two
FROM_TWO=0 # take-overs from two survivors, which agreed
N_SAFE_STOP=0
N_DOUBT_APPLIED=0
ALL_WRONG=0
ALL_SENT=0
ALL_DOUBT=0
ALL_APPLIED=0
R=0
while [ $R -lt "$ROUNDS" ] || { { [ $TAKEBACKS -lt "$MIN_TAKEBACKS" ] || [ $CHOSE -lt "$MIN_CHOSE" ]; } && [ $R -lt "$MAX_ROUNDS" ]; }; do
    SEED=$((SEED0 + R))
    R=$((R + 1))
    RANDOM=$SEED
    # Every number of the round, before anything is started, so that a seed gives the same steps however
    # long the group takes.
    DRAWN=
    STEP=0
    while [ $STEP -lt "$STEPS" ]; do
        STEP=$((STEP + 1))
        case $((RANDOM % 12)) in
        0) MS=0 ;;
        1) MS=$((RANDOM % 21)) ;;
        *) MS=$((150 + RANDOM % 301)) ;;
        esac
        DRAWN="$DRAWN $MS.$((RANDOM % 3)).$((RANDOM % 10)).$((RANDOM % 2)).$((RANDOM % 51)).$((RANDOM % 301))"
    done
    if [ $R -le "$ROUNDS" ]; then
        echo "== S33 round $R of $ROUNDS, seed $SEED =="
    else
        echo "== S33 round $R, seed $SEED: one more, because only $TAKEBACKS of the $MIN_TAKEBACKS take-backs wanted have been completed, or only $CHOSE of the $MIN_CHOSE that had to choose =="
    fi
    forget_group
    rm -f "$HOLD"
    NPROXY=0
    LAG=$((SEED % 4))
    SVC_OPTS=
    if [ $LAG -lt 3 ]; then
        SVC_OPTS="-f .r$LAG.:lag:0:2"
        echo "-- the replica of slot $LAG is slow in this round: 2 ms before it applies a request"
    else
        echo "-- no replica is slow to apply a request in this round"
    fi
    if [ $((SEED % 3)) -eq 2 ]; then
        SVC_OPTS="$SVC_OPTS -f .:tardy:0:1"
        echo "-- every replica answers late in this round: 1 ms after it has applied a request"
    fi
    [ -n "$SVC_OPTS" ] && SVC_OPTS="-- $SVC_OPTS"
    start_keep s33.proxy.$SEED.0.log $SVC_OPTS || finish S33
    LOGS=s33.proxy.$SEED.0.log
    PIDS=
    for C in 0 1 2; do
        ./counter_client -p 10 -K -H "$HOLD" -u $((BITS * C)):$BITS $SERVICE 0 >s33.client.$SEED.$C.log 2>&1 &
        PIDS="$PIDS $!"
    done
    # All three at one priority, so that with a slow replica no client is served ahead of the others. No step before each has had 100 answers:
    # a client's first two messages (it reads the total, and tries an unknown op) are not covered by -K.
    wait_until 300 sh -c "grep -q '^progress' s33.client.$SEED.0.log && grep -q '^progress' s33.client.$SEED.1.log && grep -q '^progress' s33.client.$SEED.2.log" \
        || bad "the three clients did not all get going"

    PLAN=
    PENDING=0 # 1: a replica was given a fault and the group has not been seen to repair it
    OVER=0
    ROUND_TAKEBACKS=0
    for D in $DRAWN; do
        [ $OVER -eq 0 ] || break
        OLDIFS=$IFS
        IFS=.
        set -- $D
        IFS=$OLDIFS
        MS=$1
        SLOT=$2
        WAIT=$4
        GAP=$5
        DELAY=$6
        case $3 in
        0 | 1 | 2 | 3 | 4) KIND=proxy ;;
        5 | 6) KIND=kill ;;
        7 | 8) KIND=flip ;;
        *) KIND=both ;;
        esac
        [ $PENDING -eq 1 ] && KIND=proxy
        pause_ms $MS
        case $KIND in
        proxy)
            PLAN="$PLAN $MS:proxy"
            proxy_kill $DELAY
            ;;
        both)
            if replica_fault kill $SLOT; then
                PLAN="$PLAN $MS:kill.$SLOT+${GAP}ms:proxy"
            else
                PLAN="$PLAN $MS:proxy"
            fi
            pause_ms $GAP
            proxy_kill $DELAY
            ;;
        *)
            if replica_fault $KIND $SLOT; then
                if [ $WAIT -eq 1 ]; then
                    PLAN="$PLAN $MS:$KIND.$SLOT:repaired"
                    if wait_until 300 repaired; then
                        PENDING=0
                    else
                        bad "the group did not repair the $KIND of slot $SLOT within 30 s (mode=$(dstat mode) resync_step=$(dstat resync_step) states: $(dstat replica.0.state) $(dstat replica.1.state) $(dstat replica.2.state)); the proxy's last lines: $(why)"
                        OVER=1
                    fi
                else
                    PLAN="$PLAN $MS:$KIND.$SLOT"
                fi
            else
                PLAN="$PLAN $MS:none"
            fi
            ;;
        esac
    done
    # The step that is not random: nothing on its way, one replica's state differs, the proxy is killed.
    if [ $OVER -eq 0 ]; then
        QSLOT=$((SEED % 3))
        if [ $PENDING -eq 1 ]; then
            wait_until 300 repaired || bad "the group did not repair the last fault within 30 s (mode=$(dstat mode)); the proxy's last lines: $(why)"
            PENDING=0
        fi
        if hold_clients "before the quiet flip"; then
            QT=$(replica_total $QSLOT)
            inject flip $QSLOT
            sleep 0.2
            check "with the clients held, the replica of slot $QSLOT holds another total ($(replica_total $QSLOT), it was $QT)" [ "$(replica_total $QSLOT)" != "$QT" ]
            PLAN="$PLAN held:flip.$QSLOT+proxy"
            proxy_kill 0 held
            if [ $OVER -eq 0 ]; then
                QOTHERS=$(others $QSLOT)
                check "the state taken is that of the two that agreed, slots ${QOTHERS% *} and ${QOTHERS#* }, of three that answered" \
                    grep -E -q "^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=${QOTHERS% *},${QOTHERS#* } of survivors=3\$" "$PLOG"
            fi
            rm -f "$HOLD"
            sleep 0.5 # the clients go on: what they are answered now is judged by them
        fi
    fi
    echo "-- steps (pause in ms : what; proxy = the proxy killed and started again; kill.N, flip.N = a fault in the replica of slot N; held = with the clients held): $PLAN"

    MODE=$(dstat mode)
    if [ "$MODE" != SAFE_STOP ] && [ $OVER -eq 0 ]; then
        # The round ends with the group whole: a fault that was injected last is repaired first.
        if [ $PENDING -eq 1 ]; then
            wait_until 300 repaired || bad "the group did not repair the last fault within 30 s (mode=$(dstat mode)); the proxy's last lines: $(why)"
        fi
        check "the round ends in TRIPLEX (mode=$(dstat mode))" [ "$(dstat mode)" = TRIPLEX ]
        compare_told "at the end of the round"
    fi
    MODE=$(dstat mode)
    kill -TERM $PIDS 2>/dev/null
    for P in $PIDS; do
        wait_client "$P" 100
    done
    for C in 0 1 2; do
        client_counts s33.client.$SEED.$C.log
        D=$(sed -n 's/^counter_client: reconnects=[0-9]* in_doubt=\([0-9]*\) .*/\1/p' s33.client.$SEED.$C.log | tail -1)
        DA=$(sed -n 's/^counter_client: reconnects=[0-9]* in_doubt=[0-9]* in_doubt_applied=\([0-9]*\)$/\1/p' s33.client.$SEED.$C.log | tail -1)
        ALL_APPLIED=$((ALL_APPLIED + ${DA:-0}))
        echo "   client $C: $(grep '^counter_client: requests=' s33.client.$SEED.$C.log | tail -1 | sed 's/^counter_client: //') $(grep '^counter_client: reconnects=' s33.client.$SEED.$C.log | tail -1 | sed 's/^counter_client: //')"
        check "client $C was given no wrong answer (wrong=${C_WRONG:-?})" [ "${C_WRONG:-1}" -eq 0 ]
        check "client $C ended with PASS" grep -q '^PASS$' s33.client.$SEED.$C.log
        grep '^counter_client: request .* wrong' s33.client.$SEED.$C.log | head -5
        ALL_WRONG=$((ALL_WRONG + ${C_WRONG:-1}))
        ALL_SENT=$((ALL_SENT + ${C_SENT:-0}))
        ALL_DOUBT=$((ALL_DOUBT + ${D:-0}))
    done
    if [ -e "/proc/$PROXY" ]; then
        stop_proxy
        check "the last proxy of the round ends with status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    fi
    check "no proxy of the round logged a fatal error" sh -c "! grep -q '^tmr_proxy: fatal' $LOGS"
    echo "-- round $R: $((NPROXY + 1)) proxies, $ROUND_TAKEBACKS take-backs completed and compared, ended in $MODE"
    [ "$fail" -ne 0 ] && grep -E '^tmr_proxy: (keep|takeover|fault|start failed|failed|fatal|resync aborted|snapshot mismatch|no majority)' $LOGS | tail -40
    kill_leftovers
    # A long run must not fill the target's disk: the logs of a round in which nothing failed are removed.
    # Those of a round that ended in SAFE_STOP are kept, and so is everything once a check has failed.
    if [ "$fail" -eq 0 ] && [ "$MODE" != SAFE_STOP ]; then
        rm -f $LOGS s33.client.$SEED.0.log s33.client.$SEED.1.log s33.client.$SEED.2.log
    fi
done
rm -f "$HOLD"
echo "-- $R rounds: $TAKEBACKS take-backs completed and compared with what the clients were told; $N_SAFE_STOP rounds ended in SAFE_STOP; $ALL_SENT requests sent, $ALL_DOUBT without an answer, of which the clients later found $ALL_APPLIED applied ($N_DOUBT_APPLIED of them were still in doubt at a comparison, and the state was one ahead); wrong answers: $ALL_WRONG"
check "no wrong answer in the whole run ($ALL_WRONG)" [ "$ALL_WRONG" -eq 0 ]
if [ $TAKEBACKS -ge "$MIN_TAKEBACKS" ]; then
    ok "$TAKEBACKS take-backs were completed; at least $MIN_TAKEBACKS were wanted"
else
    bad "only $TAKEBACKS take-backs were completed in $R rounds; at least $MIN_TAKEBACKS were wanted. Too little was tested"
fi
if [ $CHOSE -ge "$MIN_CHOSE" ]; then
    ok "$CHOSE take-overs had to choose, two of three survivors that agreed against one that differed; at least $MIN_CHOSE were wanted. $FROM_TWO more were made from two survivors"
else
    bad "only $CHOSE take-overs had to choose between survivors that differed; at least $MIN_CHOSE were wanted. Too little was tested"
fi
finish S33
