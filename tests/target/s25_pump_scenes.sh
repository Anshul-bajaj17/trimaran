#!/bin/sh
# S25: the five scenes of the infusion pump simulation, without the dash, in all three configurations.
# Added with decision 38 (PLAN.md 6.8); scene 5 and the words under- and over-infusion since its answers, as
# S22 is for the lander; the cap since 6.10. A simulation, not a medical device.
#
# Each scene runs three pumps at once, with the same client code, the same seed and the same faults:
#   protected     asks dose.tmr, tmr_proxy in front of three dose_svc replicas
#   restart-only  asks dose.single, one dose_svc, restarted if it dies (demo/pump/single_dose.sh, demo/restarter.c)
#   unprotected   asks dose.bare, one dose_svc that nobody restarts
# The proxy and libtmr_replica are the ones the lander and the counter use.
#   scene 1  no faults
#   scene 2  one flipped bit of the state (slot 0), drawn from all 192 bits; the service stays up
#   scene 3  a crash (slot 1) and, far later, a hang (slot 2)
#   scene 4  two faults that overlap: a flipped bit of the prescribed rate in slot 0, and a hang in slot 1
#            three ticks later, while slot 0 is still being replaced
#   scene 5  one flipped bit of the prescribed volume (slot 0), which no answer shows until late; the
#            protected group runs with the state scrub on, -s 10
# Each scene runs the seed the demo runs it with (pumpctl -d): seed 1, and for scene 2 the first seed in
# which the flipped bit ends in an over-infusion for a pump with nothing to check its service (seed 4).
# S25_SEED=<n> runs every scene with that seed instead; then what the flip of scene 2 does is reported,
# not required. Paced at S25_PACE ms a tick (default 10); a replica the proxy restarts waits 300 ms.
#
# Passes when
#   - scene 1: all three deliver as prescribed, finished by the service, with no wrong answer and the same
#     trajectory, the one the model gives for that seed
#   - scene 2: the protected pump delivers as prescribed with 0 wrong answers along the trajectory of its
#     seed without faults. The two others ran on a service that stayed up: nothing was restarted, every
#     tick was answered, the two ran the same trajectory. With the demo's seed: both took wrong answers and
#     ended in an over-infusion, and the proxy found the flip by the vote and replaced and resynced the replica
#   - scene 3: the protected pump as in scene 1, with a crash and a timeout masked and two resyncs.
#     Restart-only and unprotected: the pump stopped with an alarm at the tick of the crash and stayed
#     stopped. The service was restarted once, and the restarted service began with a count of 0
#     delivered while the pump had given more: it has lost the count
#   - scene 4: the protected pump stopped with an alarm at the tick of the hang with 0 wrong answers; the
#     group is in SAFE_STOP and the pump's refused request is the one the proxy could not decide. The two
#     others took wrong answers and stopped with an alarm at the hang; nothing was restarted
#   - scene 5: the protected pump delivers as prescribed with 0 wrong answers along the clean trajectory;
#     the scrub took slot 0 out (detect_scrub=1, no mismatch, no suspect) after the flip and before the first
#     wrong answer any comparison pump got, and the replica was resynced. With the demo's seed for it the
#     two others got their first wrong answer at least 100 ticks after the flip and over-infused
#   - scenes 2 and 5, whatever the seed: the run of each comparison pump is the one the model gives for
#     that flip alone (pumpctl -f): the outcome, the true volume, the highest rate, the wrong answers and
#     whether the simulation's cap ended it. In scene 5 with the demo's seed the pump was not stopped at
#     the over-infusion limit: it ran on until its service said the infusion was done, and the volume it
#     reports is far above that limit
#   - the cap: with the first seed whose flip of scene 5 makes the service run on without end, an
#     unprotected pump is ended by the simulation at three times the prescription, says so, and reports
#     the volume the model gives
#   - every fault each service took is in its log with the seed, and each pump's log has the plan
cd "$(dirname "$0")" || exit 2
. ./lib.sh
. ./single_dose.sh

PACE=${S25_PACE:-10}

seed_of() {
    if [ -n "$S25_SEED" ]; then
        echo "$S25_SEED"
    else
        ./pumpctl -d "$1"
    fi
}

kill_pump() {
    single_dose_stop
    slay -f -Q -s SIGKILL restarter tmr_proxy pump_sim pump_dash dose_svc >/dev/null 2>&1
}

# pv <log> <key>: a value from the line pump_sim prints when the infusion has ended
pv() {
    grep '^pump_sim: service=.* outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# v <protected|restart-only|unprotected> <scene> <key>
v() {
    case $1 in
    unprotected) pv s25.pump.bare.$2.log "$3" ;;
    restart-only) pv s25.pump.single.$2.log "$3" ;;
    *) pv s25.pump.tmr.$2.log "$3" ;;
    esac
}

# mval <key> <line of pumpctl -f>: a value from the model's line
mval() {
    echo "$2" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

# as_model <scene>: after scene 2 or 5. Each comparison pump ran as the model says a pump runs whose
# service took that one flip and nothing checked it.
as_model() {
    AM=$(./pumpctl -f "$SEED" "$1")
    echo "-- the model: $AM"
    for W in restart-only unprotected; do
        check "$W: the run is the model's: outcome, true volume, highest rate, wrong answers, capped ($(v $W $1 outcome) $(v $W $1 delivered_ul) uL, $(v $W $1 max_rate_ul) uL a tick, wrong=$(v $W $1 wrong), capped=$(v $W $1 capped))" \
            [ "$(v $W $1 outcome) $(v $W $1 delivered_ul) $(v $W $1 max_rate_ul) $(v $W $1 wrong) $(v $W $1 capped)" = "$(mval outcome "$AM") $(mval delivered_ul "$AM") $(mval max_rate_ul "$AM") $(mval wrong "$AM") $(mval capped "$AM")" ]
    done
}

# taken <log> <name pattern>: the lines in which a service says it took a fault
taken() {
    grep -c "^dose_svc: $2 fault seed=$SEED tick=" "$1"
}

scene() {
    SC=$1
    SEED=$(seed_of "$SC")
    CLEAN=$(./pumpctl -c "$SEED" | sed -n 's/.* clean_hash=\([0-9a-f]*\).*/\1/p')
    OPTS=$(./pumpctl -o "$SEED" "$SC")
    ./pumpctl "$SEED" "$SC"
    ./dose_svc -B $OPTS dose.bare >s25.bare.$SC.log 2>&1 &
    BARE=$!
    single_dose_start s25.single.$SC.log $OPTS || bad "the restarter could not be started"
    wait_until 50 test -e /dev/name/local/dose.bare || bad "dose.bare did not register its name"
    wait_until 50 test -e /dev/name/local/dose.single || bad "dose.single did not register its name under the restarter"
    SERVICE=dose.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s25.proxy.$SC.log
    SOPT=
    [ "$SC" = 5 ] && SOPT="-s 10"
    ./tmr_proxy $SOPT $SERVICE ./dose_svc $OPTS -L 300 >"$PLOG" 2>&1 &
    PROXY=$!
    if ! wait_until 100 test -e /dev/name/local/$SERVICE; then
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
        finish S25
    fi
    ./pump_sim -S "$SEED" -s "$SC" -p "$PACE" dose.bare >s25.pump.bare.$SC.log 2>&1 &
    PB=$!
    ./pump_sim -S "$SEED" -s "$SC" -p "$PACE" dose.single >s25.pump.single.$SC.log 2>&1 &
    PS=$!
    bounded 900 ./pump_sim -S "$SEED" -s "$SC" -p "$PACE" dose.tmr >s25.pump.tmr.$SC.log 2>&1
    rc=$?
    grep -v '^pump_sim: fault plan' s25.pump.tmr.$SC.log
    [ "$rc" -eq 0 ] || bad "pump_sim dose.tmr: exit status $rc"
    # A pump whose single service hangs waits for an answer that never comes, so the single services are
    # stopped once their pumps have said how the infusion ended.
    wait_until 900 grep -q '^pump_sim: service=.* outcome=' s25.pump.bare.$SC.log || bad "the unprotected pump did not end"
    wait_until 900 grep -q '^pump_sim: service=.* outcome=' s25.pump.single.$SC.log || bad "the restart-only pump did not end"
    # The restarter starts a service that crashed again at once; give it the moment to say so.
    sleep 0.5
    SINGLE_RESTARTS=$(single_dose_restarts s25.single.$SC.log)
    kill -KILL "$BARE" 2>/dev/null
    RESTARTER=$SINGLED_PID
    single_dose_stop
    wait_client "$PB" 100
    wait_client "$PS" 100
    echo "-- the restart-only pump (its service was restarted $SINGLE_RESTARTS times):"
    grep -v '^pump_sim: fault plan' s25.pump.single.$SC.log
    grep '^dose_svc: dose\.single started ' s25.single.$SC.log
    echo "-- the unprotected pump:"
    grep -v '^pump_sim: fault plan' s25.pump.bare.$SC.log
    stop_proxy
    proxy_events | grep -v '^tmr_proxy: replica slot='
    wait "$BARE" 2>/dev/null
    check "the restarter of the single service is gone (pid $RESTARTER)" [ -n "$RESTARTER" -a ! -e "/proc/$RESTARTER" ]
    for L in s25.pump.bare.$SC.log s25.pump.single.$SC.log s25.pump.tmr.$SC.log; do
        check "$L: the plan is logged with its seed" \
            [ "$(grep -c "^pump_sim: fault plan seed=$SEED scene=$SC " "$L")" -eq "$(./pumpctl "$SEED" "$SC" | grep -c ' fault ')" ]
    done
}

protected_clean() {
    check "protected: delivered as prescribed, finished by the service, no wrong answer, nothing refused ($(v protected $1 outcome) wrong=$(v protected $1 wrong) refused=$(v protected $1 refused))" \
        [ "$(v protected $1 outcome) $(v protected $1 finished) $(v protected $1 wrong) $(v protected $1 refused) $(v protected $1 alarm_tick)" = "DELIVERED_AS_PRESCRIBED 1 0 0 0" ]
    check "protected: the trajectory of seed $SEED without faults ($(v protected $1 hash))" \
        [ -n "$CLEAN" -a "$(v protected $1 hash)" = "$CLEAN" ]
    expect_stat mode TRIPLEX
    expect_stat refused 0
    expect_stat no_majority 0
}

kill_leftovers
kill_pump
./pumpctl -l

echo "== S25 scene 1: no faults (seed $(seed_of 1)) =="
scene 1
for W in unprotected restart-only protected; do
    check "$W: delivered as prescribed, finished, no wrong answer, nothing refused ($(v $W 1 outcome) delivered_ul=$(v $W 1 delivered_ul))" \
        [ "$(v $W 1 outcome) $(v $W 1 finished) $(v $W 1 wrong) $(v $W 1 refused)" = "DELIVERED_AS_PRESCRIBED 1 0 0" ]
done
HASH=$(v protected 1 hash)
check "all three ran the same trajectory (hash $HASH)" [ "$(v unprotected 1 hash) $(v restart-only 1 hash)" = "$HASH $HASH" ]
check "and it is the trajectory the model gives for seed $SEED without faults" [ "$HASH" = "$CLEAN" ]
expect_stat faults_detected 0
check "nothing was restarted" [ "$SINGLE_RESTARTS" = 0 ]

echo "== S25 scene 2: one flipped bit; the service stays up (seed $(seed_of 2)) =="
scene 2
protected_clean 2
expect_log_count "the replica in slot 0 took the flip" "^dose_svc: dose\.tmr\.r0\.g1 fault seed=$SEED tick=.* kind=flip" 1
for W in restart-only unprotected; do
    check "$W: every tick was answered, by a service that stayed up (refused=$(v $W 2 refused) alarm_tick=$(v $W 2 alarm_tick))" \
        [ "$(v $W 2 refused) $(v $W 2 alarm_tick)" = "0 0" ]
done
check "restart-only: the service stayed up, so nothing was restarted (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 0 ]
check "restart-only and unprotected ran the same trajectory ($(v restart-only 2 hash))" \
    [ "$(v restart-only 2 hash)" = "$(v unprotected 2 hash)" ]
check "each single service took the flip" \
    [ "$(taken s25.single.2.log 'dose\.single') $(taken s25.bare.2.log 'dose\.bare')" = "1 1" ]
as_model 2
if [ -z "$S25_SEED" ]; then
    # The seed of scene 2 is chosen: the first whose flip ends in an over-infusion. The demo shows that, so it is
    # required here, for that seed only.
    for W in restart-only unprotected; do
        check "$W: took wrong answers and ended in an over-infusion, with its service up ($(v $W 2 outcome) wrong=$(v $W 2 wrong) max_rate_ul=$(v $W 2 max_rate_ul) delivered_ul=$(v $W 2 delivered_ul))" \
            [ "$(v $W 2 outcome)" = OVER_INFUSION -a "$(v $W 2 wrong)" -gt 0 ]
    done
    for K in faults_masked restarts resyncs_completed detect_mismatch; do
        expect_stat $K 1
    done
    CENSUS=$(./pumpctl -n 1 200 | sed -n 's/^census: flip=scene2 .* over_infusion=\([0-9]*\) .*/\1/p')
    check "the count on the demo's caption comes from the model: over-infused in $CENSUS of 200 such runs" [ "${CENSUS:-0}" -gt 0 ]
else
    echo "-- reported, not required: restart-only $(v restart-only 2 outcome) wrong=$(v restart-only 2 wrong); unprotected $(v unprotected 2 outcome) wrong=$(v unprotected 2 wrong)"
fi

echo "== S25 scene 3: a crash, and later a hang (seed $(seed_of 3)) =="
scene 3
CRASH=$(./pumpctl "$SEED" 3 | sed -n 's/.* tick=\([0-9]*\) kind=crash .*/\1/p')
protected_clean 3
for K in faults_masked restarts resyncs_completed; do
    expect_stat $K 2
done
for K in detect_crash detect_timeout; do
    expect_stat $K 1
done
expect_log_count "two replicas took their faults" "^dose_svc: dose\.tmr\.r[12]\.g1 fault seed=$SEED tick=" 2
for W in restart-only unprotected; do
    check "$W: the pump stopped with an alarm at the crash, tick $CRASH, and stayed stopped ($(v $W 3 outcome) alarm_tick=$(v $W 3 alarm_tick) refused=$(v $W 3 refused))" \
        [ "$(v $W 3 outcome) $(v $W 3 alarm_tick) $(v $W 3 refused) $(v $W 3 wrong)" = "STOPPED_WITH_ALARM $CRASH 1 0" ]
done
check "restart-only: the service was restarted once, after the crash (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 1 ]
STARTS=$(sed -n 's/^dose_svc: dose\.single started pid=[0-9]* delivered_ul=\([0-9-]*\) .*/\1/p' s25.single.3.log | tr '\n' ' ')
check "restart-only: the restarted service began with a count of 0 delivered (its starts: $STARTS), while the pump had given $(v restart-only 3 delivered_ul) uL: it has lost the count" \
    [ "$STARTS" = "0 0 " -a "$(v restart-only 3 delivered_ul)" -gt 0 ]
check "unprotected: nobody restarted its service; it took the crash" [ "$(taken s25.bare.3.log 'dose\.bare')" = 1 ]

echo "== S25 scene 4: two faults that overlap (seed $(seed_of 4)) =="
scene 4
HANG=$(./pumpctl "$SEED" 4 | sed -n 's/.* tick=\([0-9]*\) kind=hang .*/\1/p')
check "protected: stopped with an alarm at the hang, tick $HANG, with no wrong answer ($(v protected 4 outcome) alarm_tick=$(v protected 4 alarm_tick) wrong=$(v protected 4 wrong))" \
    [ "$(v protected 4 outcome) $(v protected 4 alarm_tick) $(v protected 4 wrong)" = "STOPPED_WITH_ALARM $HANG 0" ]
check "protected: the pump's refused request ($(v protected 4 refused)) is the one the proxy could not decide and those it refused ($(pstat no_majority) + $(pstat refused))" \
    [ "$(v protected 4 refused)" -eq $(($(pstat refused) + $(pstat no_majority))) ]
check "protected: the first request without an answer was refused with EIO" \
    grep -q 'ALARM: no answer from the dose service (Input/output error)' s25.pump.tmr.4.log
expect_stat mode SAFE_STOP
expect_stat no_majority 1
expect_stat faults_masked 1
for W in restart-only unprotected; do
    check "$W: took wrong answers, then stopped with an alarm at the hang, tick $HANG (wrong=$(v $W 4 wrong) $(v $W 4 outcome) alarm_tick=$(v $W 4 alarm_tick))" \
        [ "$(v $W 4 wrong)" -gt 0 -a "$(v $W 4 alarm_tick)" = "$HANG" ]
done
check "restart-only: a hang is not a death, so nothing was restarted (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 0 ]
check "restart-only and unprotected ran the same trajectory ($(v restart-only 4 hash))" \
    [ "$(v restart-only 4 hash)" = "$(v unprotected 4 hash)" ]
echo "== S25 scene 5: a flip no answer shows until late; the scrub is on, -s 10 (seed $(seed_of 5)) =="
scene 5
FLIP=$(./pumpctl "$SEED" 5 | sed -n 's/.* tick=\([0-9]*\) kind=flip .*/\1/p')
protected_clean 5
for K in faults_masked restarts resyncs_completed detect_scrub; do
    expect_stat $K 1
done
for K in detect_mismatch suspects; do
    expect_stat $K 0
done
check "the protected group was scrubbed (scrubs_completed=$(pstat scrubs_completed))" [ "$(pstat scrubs_completed)" -gt 0 ]
expect_log_count "the replica in slot 0 took the flip" "^dose_svc: dose\.tmr\.r0\.g1 fault seed=$SEED tick=.* kind=flip" 1
FOUND=$(sed -n 's/^tmr_proxy: fault: slot=0 gen=1 .* kind=scrub_digest seq=\([0-9]*\) .*/\1/p' "$PLOG" | head -1)
FIRST_WRONG=$(sed -n 's/^pump_sim: dose\.single tick=\([0-9]*\) wrong answer.*/\1/p' s25.pump.single.5.log | head -1)
echo "-- the flip struck at tick $FLIP; the scrub found it at request $FOUND; the first wrong answer the restart-only pump got was at tick ${FIRST_WRONG:-none}"
check "the scrub took slot 0 out after the flip and before any answer was wrong (flip $FLIP, scrub $FOUND, first wrong answer ${FIRST_WRONG:-none})" \
    [ -n "$FOUND" -a "$FOUND" -ge "$FLIP" -a "$FOUND" -lt "${FIRST_WRONG:-999999}" ]
for W in restart-only unprotected; do
    check "$W: every tick was answered, by a service that stayed up (refused=$(v $W 5 refused))" [ "$(v $W 5 refused)" = 0 ]
done
check "restart-only: nothing was restarted (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 0 ]
check "restart-only and unprotected ran the same trajectory" [ "$(v restart-only 5 hash)" = "$(v unprotected 5 hash)" ]
as_model 5
if [ -z "$S25_SEED" ]; then
    OVER=$(./pumpctl -l | tr ' ' '\n' | sed -n 's/^over_infusion_above_ul=//p')
    for W in restart-only unprotected; do
        check "$W: wrong answers only late, then an over-infusion ($(v $W 5 outcome) wrong=$(v $W 5 wrong) delivered_ul=$(v $W 5 delivered_ul))" \
            [ "$(v $W 5 outcome)" = OVER_INFUSION -a "$(v $W 5 wrong)" -gt 0 ]
        check "$W: the pump was not stopped at the over-infusion limit, $OVER uL: it ran on until its service said the infusion was done, and gave $(v $W 5 delivered_ul) uL (finished=$(v $W 5 finished) capped=$(v $W 5 capped))" \
            [ "$(v $W 5 finished) $(v $W 5 capped)" = "1 0" -a "$(v $W 5 delivered_ul)" -gt $((OVER + 10000)) ]
    done
    check "restart-only: the first wrong answer came at least 100 ticks after the flip (${FIRST_WRONG:-none})" \
        [ -n "$FIRST_WRONG" -a "${FIRST_WRONG:-0}" -ge $((FLIP + 100)) ]
fi

echo "== S25, the cap: a service that would run on without end =="
CAP=$(./pumpctl -l | tr ' ' '\n' | sed -n 's/^run_capped_at_ul=//p')
CAPSEED=
s=1
while [ $s -le 200 ] && [ -z "$CAPSEED" ]; do
    ./pumpctl -f $s 5 | grep -q ' capped=1' && CAPSEED=$s
    s=$((s + 1))
done
if [ -z "$CAPSEED" -o -z "$CAP" ]; then
    bad "the model names no cap (run_capped_at_ul=$CAP), or has no seed from 1 to 200 whose flip of scene 5 runs into it"
else
    SEED=$CAPSEED
    AM=$(./pumpctl -f "$SEED" 5)
    ./pumpctl "$SEED" 5
    echo "-- seed $SEED; the model: $AM"
    ./dose_svc -B $(./pumpctl -o "$SEED" 5) dose.bare >s25.bare.cap.log 2>&1 &
    BARE=$!
    wait_until 50 test -e /dev/name/local/dose.bare || bad "dose.bare did not register its name"
    bounded 600 ./pump_sim -S "$SEED" -s 5 dose.bare >s25.pump.bare.cap.log 2>&1
    rc=$?
    kill -KILL "$BARE" 2>/dev/null
    wait "$BARE" 2>/dev/null
    grep -v '^pump_sim: fault plan' s25.pump.bare.cap.log
    [ "$rc" -eq 0 ] || bad "pump_sim dose.bare: exit status $rc"
    L=s25.pump.bare.cap.log
    check "the simulation ended the run at its cap, $CAP uL, three times the prescription; the service had not ended it ($(pv $L outcome) capped=$(pv $L capped) finished=$(pv $L finished) delivered_ul=$(pv $L delivered_ul))" \
        [ "$(pv $L outcome) $(pv $L capped) $(pv $L finished)" = "OVER_INFUSION 1 0" -a "$(pv $L delivered_ul)" -ge "$CAP" ]
    check "the pump says so in its log" grep -q "^pump_sim: dose\.bare tick=[0-9]* the simulation's cap: the pump has given $(pv $L delivered_ul) uL, 3 times the prescription" $L
    check "the run is the model's: true volume, highest rate, wrong answers ($(pv $L delivered_ul) uL, $(pv $L max_rate_ul) uL a tick, wrong=$(pv $L wrong))" \
        [ "$(pv $L delivered_ul) $(pv $L max_rate_ul) $(pv $L wrong)" = "$(mval delivered_ul "$AM") $(mval max_rate_ul "$AM") $(mval wrong "$AM")" ]
    check "it was ended by the volume, not by the limit on ticks ($(pv $L ticks) ticks; the limit is $(./pumpctl -l | tr ' ' '\n' | sed -n 's/^run_capped_at_ticks=//p'))" \
        [ "$(pv $L ticks)" -lt "$(./pumpctl -l | tr ' ' '\n' | sed -n 's/^run_capped_at_ticks=//p')" ]
fi
kill_pump
finish S25
