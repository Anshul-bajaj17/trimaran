#!/bin/sh
# S22: the four scenes of the lander demo, without the dash, in all three
# configurations. Added in stage 5 (PLAN.md 2.10); four scenes and the
# restart-only configuration since 25 November 2026 (PLAN.md 6.5).
#
# Each scene flies three landers at once, with the same client code, the
# same seed and the same faults:
#   protected     asks guidance.tmr, tmr_proxy in front of three replicas
#   restart-only  asks guidance.single, one guidance_svc, restarted if it dies
#                 (demo/lander/single_guidance.sh, demo/restarter.c)
#   unprotected   asks guidance.bare, one guidance_svc that nobody restarts
# The faults come from the seed (faultctl) and are given to all services
# alike; a service that runs alone takes every fault of the scene.
#   scene 1  no faults
#   scene 2  one flipped bit of the state (slot 0); the service stays alive
#   scene 3  a crash (slot 1) and, far later, a hang (slot 2)
#   scene 4  two faults that overlap: a flipped bit in slot 0, and a hang in
#            slot 1 three ticks later, while slot 0 is still being replaced
#   scene 5  the supervised process is killed on both sides at one moment, the
#            single service and the proxy; our restarter starts the service
#            again, and the proxy runs under slm, which our configuration
#            (slm_proxy.sh) tells to start it again; the proxy runs with -k and takes the state back (PLAN.md 13.13).
#            Flown by the demo's own script (demo_run.sh, DEMO_SCENES=5), two
#            landers, on a target with the security policy; elsewhere it is
#            not flown and the test says so
# Each scene flies the seed the demo flies it with (faultctl -d): seed 1,
# and for scene 2 the first seed in which the flipped bit crashes a lander
# that has nothing to check its guidance before a descent without faults
# would have ended (seed 8; lander.h says why). S22_SEED=<n> flies every
# scene with that seed instead. How a lander came down is said in the
# simulator's words (landing= in its last line: a soft landing, a hard
# landing or a crash, by the two limits of lander.h). The landers are
# paced (S22_PACE ms per tick, default 10) and a replica that the proxy
# restarts waits 300 ms before it registers its name, so that the restart of
# scene 3 is over before the next fault and the one of scene 4 is not.
#
# Passes when
#   - scene 1: all three land softly on guidance, with no wrong answer, no
#     tick without an answer and the same trajectory hash, which is the one
#     the model gives for that seed
#   - scene 2: the protected lander lands softly with 0 wrong answers, no
#     tick without an answer and the trajectory of its seed without faults;
#     the proxy found the flipped bit by the vote, replaced and resynced the
#     replica and is TRIPLEX. The two others took wrong answers on a service
#     that stayed alive: nothing was restarted, no tick was without an
#     answer, and the two flew the same trajectory. With the demo's seed for
#     this scene, which was chosen for it, both crashed
#   - scene 3: the protected lander as in scene 2, with two faults masked,
#     a crash and a timeout. Restart-only: the service was restarted once,
#     after the crash; the lander fell back at the tick of the crash,
#     returned to guidance when the restarted service answered, got answers
#     from it that the oracle calls wrong (it had lost its state), and lost
#     guidance for good at the hang, which is not a death. Unprotected:
#     lost guidance at the crash and never got it back
#   - scene 4: the protected lander has 0 wrong answers, flies by the backup
#     law from the tick of the second fault and lands; the group is in
#     SAFE_STOP and the lander's refusals are the proxy's. The two others
#     took wrong answers and lost guidance at the hang; nothing was restarted
#   - scene 5: the protected lander has 0 wrong answers by the oracle that
#     follows the requests the service was given (lander_sim -K); it lost
#     guidance when the proxy was killed, flew by the backup law, returned
#     to guidance once and was on it at touchdown. The proxy's log
#     shows two starts under slm; the second took the state over from three survivors that
#     agreed, and the group ended TRIPLEX. The restarter restarted the single service
#     once
#   - every fault each service took is in its log with the seed, and each
#     lander's log has the plan with the seed
# How the restart-only and the unprotected lander come down (softly, hard
# or in a crash, and how fast) is printed and not required (PLAN.md decision
# 36), except in scene 2 with the demo's own seed for it.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

PACE=${S22_PACE:-10}

# seed_of <scene>: the seed the demo flies that scene with (demo_seed() in lander_model.c: 1, and for scene 2
# the first seed in which the flipped bit crashes a lander that has nothing to check its guidance), or
# S22_SEED for every scene if that is set
seed_of() {
    if [ -n "$S22_SEED" ]; then
        echo "$S22_SEED"
    else
        ./faultctl -d "$1"
    fi
}

# scene <n>: starts the three services with the scene's faults, flies the three landers at once, stops the
# services
scene() {
    SC=$1
    SEED=$(seed_of "$SC")
    # The trajectory hash of this seed's descent without faults, worked out in the model.
    CLEAN=$(./faultctl -c "$SEED" | sed -n 's/.* clean_hash=\([0-9a-f]*\).*/\1/p')
    OPTS=$(./faultctl -o "$SEED" "$SC")
    ./faultctl "$SEED" "$SC"
    ./guidance_svc -B $OPTS guidance.bare >s22.bare.$SC.log 2>&1 &
    BARE=$!
    single_guidance_start s22.single.$SC.log $OPTS || bad "the restarter could not be started"
    wait_until 50 test -e /dev/name/local/guidance.bare || bad "guidance.bare did not register its name"
    wait_until 50 test -e /dev/name/local/guidance.single || bad "guidance.single did not register its name under the restarter"
    start_guidance s22.proxy.$SC.log -- $OPTS -L 300 || finish S22
    ./lander_sim -S "$SEED" -s "$SC" -p "$PACE" guidance.bare >s22.lander.bare.$SC.log 2>&1 &
    LB=$!
    ./lander_sim -S "$SEED" -s "$SC" -p "$PACE" guidance.single >s22.lander.single.$SC.log 2>&1 &
    LS=$!
    fly s22.lander.tmr.$SC.log -S "$SEED" -s "$SC" -p "$PACE" guidance.tmr
    # A lander whose single service hangs waits for an answer that never comes, so the single services are
    # stopped once their landers have said how they came down.
    wait_until 900 grep -q '^lander_sim: service=.* outcome=' s22.lander.bare.$SC.log \
        || bad "the unprotected lander did not come down"
    wait_until 900 grep -q '^lander_sim: service=.* outcome=' s22.lander.single.$SC.log \
        || bad "the restart-only lander did not come down"
    SINGLE_RESTARTS=$(single_guidance_restarts s22.single.$SC.log)
    kill -KILL "$BARE" 2>/dev/null
    RESTARTER=$SINGLE_PID
    single_guidance_stop
    wait_client "$LB" 100
    wait_client "$LS" 100
    echo "-- the restart-only lander (its service was restarted $SINGLE_RESTARTS times):"
    grep -v '^lander_sim: fault plan' s22.lander.single.$SC.log
    echo "-- the unprotected lander:"
    grep -v '^lander_sim: fault plan' s22.lander.bare.$SC.log
    stop_proxy
    proxy_events | grep -v '^tmr_proxy: replica slot='
    wait "$BARE" 2>/dev/null
    check "the restarter of the single service is gone (pid $RESTARTER)" [ -n "$RESTARTER" -a ! -e "/proc/$RESTARTER" ]
    for L in s22.lander.bare.$SC.log s22.lander.single.$SC.log s22.lander.tmr.$SC.log; do
        check "$L: the plan is logged with its seed" \
            [ "$(grep -c "^lander_sim: fault plan seed=$SEED scene=$SC " "$L")" -eq "$(./faultctl "$SEED" "$SC" | grep -c ' fault ')" ]
    done
}

# lv <unprotected|restart-only|protected> <scene> <key>
lv() {
    case $1 in
    unprotected) lander_value s22.lander.bare.$2.log "$3" ;;
    restart-only) lander_value s22.lander.single.$2.log "$3" ;;
    *) lander_value s22.lander.tmr.$2.log "$3" ;;
    esac
}

# faults_taken <log> <name pattern>: the lines in which a service says it took a fault
faults_taken() {
    grep -c "^guidance_svc: $2 fault seed=$SEED tick=" "$1"
}

# reported <scene>: how the two comparison landers came down; printed, not required
reported() {
    for W in restart-only unprotected; do
        echo "-- reported, not required: $W: $(lv $W $1 landing) at $(lv $W $1 touchdown_mmps) mm/s, flying by $(lv $W $1 law); wrong=$(lv $W $1 wrong) refused=$(lv $W $1 refused) returns=$(lv $W $1 returns)"
    done
    echo "-- protected: $(lv protected $1 landing) at $(lv protected $1 touchdown_mmps) mm/s, flying by $(lv protected $1 law); wrong=$(lv protected $1 wrong) refused=$(lv protected $1 refused)"
}

# protected_clean <scene>: a soft landing, no wrong answer, no tick without an answer, and the trajectory of
# that seed's descent without faults
protected_clean() {
    check "protected: a soft landing on guidance, no wrong answer, no tick without an answer ($(lv protected $1 landing) wrong=$(lv protected $1 wrong) refused=$(lv protected $1 refused))" \
        [ "$(lv protected $1 landing) $(lv protected $1 wrong) $(lv protected $1 refused) $(lv protected $1 backup_from) $(lv protected $1 law)" = "SOFT_LANDING 0 0 0 guidance" ]
    check "protected: the trajectory of seed $SEED without faults, as if nothing had happened ($(lv protected $1 hash))" \
        [ -n "$CLEAN" -a "$(lv protected $1 hash)" = "$CLEAN" ]
    expect_stat mode TRIPLEX
    expect_stat refused 0
    expect_stat no_majority 0
}

kill_leftovers

echo "== S22 scene 1: no faults (seed $(seed_of 1)) =="
scene 1
for W in unprotected restart-only protected; do
    check "$W: a soft landing on guidance, no wrong answer, no tick without an answer ($(lv $W 1 landing) wrong=$(lv $W 1 wrong) refused=$(lv $W 1 refused) backup_from=$(lv $W 1 backup_from))" \
        [ "$(lv $W 1 outcome) $(lv $W 1 landing) $(lv $W 1 wrong) $(lv $W 1 refused) $(lv $W 1 backup_from) $(lv $W 1 law)" = "LANDED SOFT_LANDING 0 0 0 guidance" ]
done
HASH=$(lv protected 1 hash)
check "all three flew the same trajectory (hash $HASH)" [ "$(lv unprotected 1 hash) $(lv restart-only 1 hash)" = "$HASH $HASH" ]
check "and it is the trajectory the model gives for seed $SEED without faults" [ "$HASH" = "$CLEAN" ]
expect_stat faults_detected 0
check "nothing was restarted" [ "$SINGLE_RESTARTS" = 0 ]

echo "== S22 scene 2: one flipped bit; the service stays alive (seed $(seed_of 2)) =="
scene 2
protected_clean 2
for K in faults_masked restarts resyncs_completed detect_mismatch; do
    expect_stat $K 1
done
expect_log_count "the replica in slot 0 took the flip" "^guidance_svc: guidance\.tmr\.r0\.g1 fault seed=$SEED tick=.* kind=flip" 1
for W in restart-only unprotected; do
    check "$W: took wrong answers (wrong=$(lv $W 2 wrong))" [ "$(lv $W 2 wrong)" -gt 0 ]
    check "$W: every tick was answered, by a service that stayed alive (refused=$(lv $W 2 refused))" \
        [ "$(lv $W 2 refused) $(lv $W 2 law)" = "0 guidance" ]
done
check "restart-only: nothing died, so nothing was restarted (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 0 ]
check "restart-only and unprotected flew the same trajectory ($(lv restart-only 2 hash))" \
    [ "$(lv restart-only 2 hash)" = "$(lv unprotected 2 hash)" ]
check "each single service took the flip" \
    [ "$(faults_taken s22.single.2.log 'guidance\.single') $(faults_taken s22.bare.2.log 'guidance\.bare')" = "1 1" ]
if [ -z "$S22_SEED" ]; then
    # The seed of scene 2 is chosen: the first in which the flipped bit crashes a lander that has nothing to
    # check its guidance, before a descent without faults would have ended. The demo shows that, so it is
    # required here, for that seed only.
    for W in restart-only unprotected; do
        check "$W: crashed, with its service alive and answering every tick ($(lv $W 2 landing) at $(lv $W 2 touchdown_mmps) mm/s)" \
            [ "$(lv $W 2 landing) $(lv $W 2 outcome)" = "CRASHED CRASHED" ]
    done
    CENSUS=$(./faultctl -n 1 200 | sed -n 's/^census: flip=scene2 .* crashed=\([0-9]*\) .*/\1/p')
    check "the count on the demo's caption comes from the model: crashed in $CENSUS of 200 such runs" [ "${CENSUS:-0}" -gt 0 ]
fi
reported 2

echo "== S22 scene 3: a crash, and later a hang (seed $(seed_of 3)) =="
scene 3
CRASH=$(./faultctl "$SEED" 3 | sed -n 's/.* tick=\([0-9]*\) kind=crash .*/\1/p')
HANG=$(./faultctl "$SEED" 3 | sed -n 's/.* tick=\([0-9]*\) kind=hang .*/\1/p')
protected_clean 3
for K in faults_masked restarts resyncs_completed; do
    expect_stat $K 2
done
for K in detect_crash detect_timeout; do
    expect_stat $K 1
done
expect_log_count "two replicas took their faults" "^guidance_svc: guidance\.tmr\.r[12]\.g1 fault seed=$SEED tick=" 2
check "restart-only: the service was restarted once, after the crash (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 1 ]
check "restart-only: fell back at the crash, tick $CRASH (backup_from=$(lv restart-only 3 backup_from))" \
    [ "$(lv restart-only 3 backup_from)" = "$CRASH" ]
check "restart-only: returned to guidance when the restarted service answered (returns=$(lv restart-only 3 returns))" \
    [ "$(lv restart-only 3 returns)" = 1 ]
check "restart-only: the restarted service's answers differ from the oracle's: it has lost its state (wrong=$(lv restart-only 3 wrong))" \
    [ "$(lv restart-only 3 wrong)" -gt 0 ]
check "restart-only: lost guidance for good at the hang, tick $HANG, which is not a death" \
    grep -q "^lander_sim: guidance\.single tick=$HANG no answer from guidance (no answer within " s22.lander.single.3.log
check "restart-only: on the backup law at touchdown (law=$(lv restart-only 3 law))" [ "$(lv restart-only 3 law)" = backup ]
check "restart-only: the service took the crash and, after it was started again, the hang" \
    [ "$(faults_taken s22.single.3.log 'guidance\.single')" = 2 ]
check "unprotected: lost guidance at the crash, tick $CRASH, and never got it back (backup_from=$(lv unprotected 3 backup_from) returns=$(lv unprotected 3 returns) law=$(lv unprotected 3 law))" \
    [ "$(lv unprotected 3 backup_from) $(lv unprotected 3 returns) $(lv unprotected 3 law)" = "$CRASH 0 backup" ]
check "unprotected: no wrong answer before the crash (wrong=$(lv unprotected 3 wrong)); the service took the crash and was gone for the hang" \
    [ "$(lv unprotected 3 wrong) $(faults_taken s22.bare.3.log 'guidance\.bare')" = "0 1" ]
reported 3

echo "== S22 scene 4: two faults that overlap (seed $(seed_of 4)) =="
scene 4
HANG=$(./faultctl "$SEED" 4 | sed -n 's/.* tick=\([0-9]*\) kind=hang .*/\1/p')
expect_lander_safe_stop s22.lander.tmr.4.log "$HANG"
expect_stat no_majority 1
expect_stat faults_masked 1
check "protected: a landing on the backup law is a hard landing ($(lv protected 4 landing) at $(lv protected 4 touchdown_mmps) mm/s)" \
    [ "$(lv protected 4 landing)" = HARD_LANDING ]
for W in restart-only unprotected; do
    check "$W: took wrong answers (wrong=$(lv $W 4 wrong))" [ "$(lv $W 4 wrong)" -gt 0 ]
    check "$W: lost guidance at the hang, tick $HANG, for good (backup_from=$(lv $W 4 backup_from) returns=$(lv $W 4 returns) law=$(lv $W 4 law))" \
        [ "$(lv $W 4 backup_from) $(lv $W 4 returns) $(lv $W 4 law)" = "$HANG 0 backup" ]
done
check "restart-only: a hang is not a death, so nothing was restarted (restarts=$SINGLE_RESTARTS)" [ "$SINGLE_RESTARTS" = 0 ]
check "restart-only and unprotected flew the same trajectory ($(lv restart-only 4 hash))" \
    [ "$(lv restart-only 4 hash)" = "$(lv unprotected 4 hash)" ]
reported 4

echo "== S22 scene 5: both supervised processes are killed; the proxy takes the state back (seed $(seed_of 1)) =="
if ! policy_in_force; then
    echo "-- no security policy is in force on this target: tmr_proxy -k does not run without one (S32), and scene 5 is not flown"
    finish S22
fi
kill_leftovers
KILL_AT=150
bounded 1200 env DEMO_SCENES=5 DEMO_PACE="$PACE" DEMO_HOLD=300 DEMO_LATE=300 DEMO_KILL_AT=$KILL_AT DEMO_JSON=s22.stream.5.jsonl \
    sh ./demo_run.sh $S22_SEED >s22.screen.5.out 2>&1
check "the demo's script flew scene 5 and ended with status 0 (it was $?)" [ $? -eq 0 ]
T=demo.lander.tmr.5.log
L=demo.lander.single.5.log
PLOG=demo.proxy.5.log
KEEP=$PWD/demo.keep.record
grep -E '^demo: scene=5|^demo: the proxy of |^restarter: |^tmr_proxy: (keep|takeover)' demo.record | sed 's/^/  | /' | cut -c1-250
grep -h '^lander_sim: ' $L $T | grep -v 'fault plan' | sed 's/^/  | /' | cut -c1-330
check "protected: no wrong answer, by the oracle that follows the requests the service was given (wrong=$(lander_value $T wrong))" \
    [ "$(lander_value $T wrong)" = 0 ]
DOUBT=$(sed -n 's/^lander_sim: guidance\.tmr oracle=requests_given in_doubt=//p' $T)
check "protected: the requests that were sent and got no answer are counted, and there is at least one ($DOUBT)" [ "${DOUBT:-0}" -ge 1 ]
FROM=$(lander_value $T backup_from)
# When: the demo's script looks at the group's count of decided requests every 20 ms and kills when it is
# $KILL_AT or more; its record says what the count was at that look. The test expects the lander to lose
# guidance at the first tick after the kill, which is after that count and, the script having two
# commands to run between its look and its kill, a few ticks after it. Why: the lander's own line for
# that tick must name the error our lander takes for a lost connection, not a refusal or its own limit.
KILLED_AT=$(sed -n 's/^demo: scene=5 killed with SIGKILL when the group had decided \([0-9]*\) requests.*/\1/p' demo.record | tail -1)
check "the script killed when the group had decided $KILL_AT requests or a few more (${KILLED_AT:-none})" \
    [ "${KILLED_AT:-0}" -ge $KILL_AT -a "${KILLED_AT:-0}" -le $((KILL_AT + 10)) ]
check "protected: it lost guidance when the proxy was killed, not before: after the ${KILLED_AT:-?} requests the group had decided then, and within 12 ticks (backup_from=$FROM)" \
    [ "${FROM:-0}" -gt "${KILLED_AT:-99999}" -a "${FROM:-0}" -le $((${KILLED_AT:-0} + 12)) ]
check "protected: at that tick the lander took its connection for lost, not refused" \
    grep -E -q "^lander_sim: guidance\.tmr tick=${FROM:-x} no answer from guidance \((Bad file descriptor|No such process)\)" $T
check "protected: it returned to guidance once and was flying by it at touchdown (returns=$(lander_value $T returns) law=$(lander_value $T law))" \
    [ "$(lander_value $T returns) $(lander_value $T law)" = "1 guidance" ]
check "protected: it landed (outcome=$(lander_value $T outcome) landing=$(lander_value $T landing) at $(lander_value $T touchdown_mmps) mm/s)" \
    [ "$(lander_value $T outcome)" = LANDED ]
expect_log_count "the proxy's log shows two starts with the record" '^tmr_proxy: keep: record=' 2
expect_log_count "the first formed the group" '^tmr_proxy: keep: start=form$' 1
expect_log_count "the second read the survivors" '^tmr_proxy: keep: start=read$' 1
expect_log "all three survivors agreed" '^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=0,1,2 of survivors=3$'
expect_log "the take-over was completed" '^tmr_proxy: takeover completed: mode=TRIPLEX '
STATS=$(grep '^tmr_proxy: stats ' "$PLOG" | tail -1)
expect_stat mode TRIPLEX
expect_stat no_majority 0
expect_stat faults_detected 0
expect_record phase ENDED
check "restart-only: the restarter restarted the service once (the record: $(grep '^restarter: restarted guidance.single' demo.record | tail -1))" \
    grep -q '^restarter: restarted guidance.single 1 times$' demo.record
check "restart-only: it returned to guidance once (returns=$(lander_value $L returns))" [ "$(lander_value $L returns)" = 1 ]
echo "-- reported, not required: restart-only: $(lander_value $L landing) at $(lander_value $L touchdown_mmps) mm/s, flying by $(lander_value $L law); wrong=$(lander_value $L wrong) refused=$(lander_value $L refused)"
echo "-- protected: $(lander_value $T landing) at $(lander_value $T touchdown_mmps) mm/s; wrong=$(lander_value $T wrong) refused=$(lander_value $T refused)"
svc_gone() {
    ! pidin -P guidance_svc -F %a 2>/dev/null | grep -q '[0-9]' && ! pidin -P tmr_proxy -F %a 2>/dev/null | grep -q '[0-9]'
}
check "nothing is left running: no proxy and no guidance_svc" svc_gone
check "the demo's slm for the proxy is gone, and no restarter runs ($(program_count restarter))" [ ! -e /dev/slm-proxy -a "$(program_count restarter)" = 0 ]
rm -f "$KEEP"
finish S22
