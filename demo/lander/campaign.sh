#!/bin/sh
# campaign.sh <first seed> <last seed>: the seeded fault campaign (PLAN.md 7.4), on the target. Run it
# through scripts/run_campaign.sh (make campaign), which keeps the transcript and writes the report; or by
# hand after make deploy: sh /tmp/tmr/campaign.sh 1 10.
#
# For every seed the faults of one run are drawn from the seed alone (campaign_plan() in lander_model.c:
# one to three faults; each a flipped bit of the state, a flipped bit of one reply, a crash or a hang; the
# tick, the slot and the bit drawn uniformly, a bit from all 128 of the state). Three landers then fly at
# once, the same program with the same seed, and each one's guidance is given the same faults:
#   tmr   tmr_proxy in front of three replicas, with the state scrub switched on
#   single  one guidance_svc, restarted if it dies (restart-only; demo/restarter.c)
#   bare  one guidance_svc that nobody restarts (unprotected)
# A service that runs alone takes every fault of the plan whose tick it lives to see; each replica of the
# protected group takes those of its own slot.
#
# It is not a test. It says what happened, whatever that was, in two kinds of lines (and once, from
# faultctl -l, limits: soft_landing_max_mmps=<v> hard_landing_max_mmps=<v>, the limits behind landing=):
#   plan: seed=<s> faults=<n> flips=<f> flips_harmless=<h> clean_hash=<hash> fault=<kind>@<tick>:<slot>...
#         from faultctl -c: the plan, and for each flip whether it changes any answer when it is injected
#         alone into a descent without other faults (worked out in the model, not on the target)
#   campaign: seed=<s> config=tmr|single|bare outcome=LANDED|CRASHED|NOT_DOWN
#         landing=SOFT_LANDING|HARD_LANDING|CRASHED|NOT_DOWN (by the limits of lander.h) law=guidance|backup
#         touchdown_mmps=<v> wrong=<w> refused=<r> returns=<n> hash=<trajectory hash>
#         took_flip=<n> took_corrupt=<n> took_crash=<n> took_hang=<n>   faults a service said it took
#         restarts=<n>            replicas the proxy brought back, or restarts of the single service
#         and for tmr the proxy's own counts when it was stopped: mode, detected, masked, by_mismatch,
#         by_timeout, by_crash, by_scrub, resyncs, resyncs_aborted, no_majority, proxy_refused, scrubs
# Counts only. Nothing is timed.
#
# Settings (not results): CAMPAIGN_PACE, milliseconds per tick (default 5); CAMPAIGN_SCRUB, requests
# between two scrubs of the protected group (default 10). The proxy's deadlines are its defaults.
cd "$(dirname "$0")" || exit 2
. ./single_guidance.sh
A=${1:-1}
B=${2:-200}
PACE=${CAMPAIGN_PACE:-5}
SCRUB=${CAMPAIGN_SCRUB:-10}

clean() {
    single_guidance_stop
    slay -f -Q -s SIGKILL lander_sim tmr_proxy guidance_svc dash >/dev/null 2>&1
}

# val <log> <key>: a value from the line a lander prints when it has come down
val() {
    grep '^lander_sim: service=.* outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# took <service log> <kind>: how many faults of that kind the services writing to that log said they took
took() {
    grep -c "^guidance_svc: .* fault seed=$s tick=[0-9]* kind=$2\$" "$1"
    return 0
}

# pv <key>: a value from the proxy's last statistics line
pv() {
    echo "$ST" | sed -n "s/.* $1=\([0-9A-Z_]*\).*/\1/p"
}

# line <config> <lander log> <service log> <restarts> [more]
line() {
    o=$(val "$2" outcome)
    echo "campaign: seed=$s config=$1 outcome=${o:-NOT_DOWN} landing=$(lv=$(val "$2" landing); echo "${lv:-NOT_DOWN}") law=$(val "$2" law) touchdown_mmps=$(val "$2" touchdown_mmps) wrong=$(val "$2" wrong) refused=$(val "$2" refused) returns=$(val "$2" returns) hash=$(val "$2" hash) took_flip=$(took "$3" 'flip bit=[0-9]*') took_corrupt=$(took "$3" 'corrupt bit=[0-9]*') took_crash=$(took "$3" crash) took_hang=$(took "$3" hang) restarts=$4${5:+ $5}"
}

# downed <log>: waits up to 120 s for a lander to say how it came down
downed() {
    i=0
    while [ $i -lt 1200 ] && ! grep -q 'outcome=' "$1"; do
        sleep 0.1
        i=$((i + 1))
    done
}

clean
uname -a
./faultctl -l
echo "campaign: seeds $A to $B, pace_ms=$PACE, scrub_every=$SCRUB"
s=$A
while [ $s -le $B ]; do
    ./faultctl -c $s
    O=$(./faultctl -o $s 9)
    ./guidance_svc -B $O guidance.bare >cp.bare.log 2>&1 &
    BARE=$!
    single_guidance_start cp.single.log $O || exit 1
    ./tmr_proxy -s $SCRUB guidance.tmr ./guidance_svc $O >cp.proxy.log 2>&1 &
    P=$!
    i=0
    while [ $i -lt 100 ] && ! [ -e /dev/name/local/guidance.tmr -a -e /dev/name/local/guidance.single -a -e /dev/name/local/guidance.bare ]; do
        sleep 0.1
        i=$((i + 1))
    done
    ./lander_sim -S $s -s 9 -p $PACE guidance.bare >cp.lb.log 2>&1 &
    ./lander_sim -S $s -s 9 -p $PACE guidance.single >cp.ls.log 2>&1 &
    ./lander_sim -S $s -s 9 -p $PACE guidance.tmr >cp.lt.log 2>&1 &
    downed cp.lt.log
    downed cp.lb.log
    downed cp.ls.log
    R=$(single_guidance_restarts cp.single.log)
    kill -KILL $BARE 2>/dev/null
    single_guidance_stop
    kill -TERM $P
    wait $P 2>/dev/null
    ST=$(grep '^tmr_proxy: stats' cp.proxy.log | tail -1)
    FATAL=$(grep -c '^tmr_proxy: fatal' cp.proxy.log)
    line tmr cp.lt.log cp.proxy.log "$(pv restarts)" "mode=$(pv mode) detected=$(pv faults_detected) masked=$(pv faults_masked) by_mismatch=$(pv detect_mismatch) by_timeout=$(pv detect_timeout) by_crash=$(pv detect_crash) by_scrub=$(pv detect_scrub) resyncs=$(pv resyncs_completed) resyncs_aborted=$(pv resyncs_aborted) no_majority=$(pv no_majority) proxy_refused=$(pv refused) scrubs=$(pv scrubs_completed) fatal=$FATAL"
    line single cp.ls.log cp.single.log "$R"
    line bare cp.lb.log cp.bare.log 0
    slay -f -Q -s SIGKILL lander_sim guidance_svc >/dev/null 2>&1
    s=$((s + 1))
done
echo "campaign: done"
