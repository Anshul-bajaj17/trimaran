#!/bin/sh
# sweep_scenes.sh [<N>]: scenes 2, 3 and 4 of the demo for seeds 1 to N (default 20), in all three
# configurations, as S22 flies them (paced at 10 ms a tick; a replica that the proxy restarts waits 300 ms
# before it registers its name). No dash. Run it through scripts/run_sweep.sh (make sweep), which keeps the
# transcript and adds the table; or on the target after make deploy: sh /tmp/tmr/sweep_scenes.sh 20.
#
# It is not a test. It says what happened for every seed and every configuration, whatever that was:
#   limits: soft_landing_max_mmps=<v> hard_landing_max_mmps=<v>      once, from faultctl -l
#   sweep: seed=<s> scene=<n> config=tmr|single|bare flip_bit=<b or ->
#          landing=SOFT_LANDING|HARD_LANDING|CRASHED|NOT_DOWN (by the limits of lander.h)
#          law=guidance|backup touchdown_mmps=<v> wrong=<w> refused=<r> returns=<n> restarts=<n>
#          mode=<the group's mode at the end, or -> hash=<trajectory hash>
#   tmr   tmr_proxy in front of three replicas; restarts are replicas the proxy brought back
#   single  one guidance_svc, restarted if it dies (demo/restarter.c); restarts are the restarter's
#   bare  one guidance_svc that nobody restarts
# law is what the lander flew by on its last tick. The three landers of a run fly at once, with the same
# seed and the same faults.
# SWEEP_SCENES picks the scenes (default "2 3 4"). SWEEP_SCENES=2 with N=200 is the count behind the demo's
# caption of scene 2: one flipped bit alone, for seeds 1 to 200.
cd "$(dirname "$0")" || exit 2
. ./single_guidance.sh
N=${1:-20}
PACE=${SWEEP_PACE:-10}
SCENES=${SWEEP_SCENES:-2 3 4}

clean() {
    single_guidance_stop
    slay -f -Q -s SIGKILL lander_sim tmr_proxy guidance_svc dash >/dev/null 2>&1
}

# val <log> <key>
val() {
    grep '^lander_sim: service=.* outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# line <config> <log> <restarts> <mode>
line() {
    echo "sweep: seed=$s scene=$sc config=$1 flip_bit=$BIT landing=$(lv=$(val "$2" landing); echo "${lv:-NOT_DOWN}") law=$(val "$2" law) touchdown_mmps=$(val "$2" touchdown_mmps) wrong=$(val "$2" wrong) refused=$(val "$2" refused) returns=$(val "$2" returns) restarts=$3 mode=$4 hash=$(val "$2" hash)"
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
echo "sweep: seeds 1 to $N, scenes $SCENES, pace_ms=$PACE"
s=1
while [ $s -le $N ]; do
    for sc in $SCENES; do
        O=$(./faultctl -o $s $sc)
        BIT=$(./faultctl $s $sc | sed -n 's/.*kind=flip slot=0 bit=\([0-9]*\).*/\1/p')
        [ -n "$BIT" ] || BIT=-
        ./guidance_svc -B $O guidance.bare >sw.bare.log 2>&1 &
        B=$!
        single_guidance_start sw.single.log $O || exit 1
        ./tmr_proxy guidance.tmr ./guidance_svc $O -L 300 >sw.proxy.log 2>&1 &
        P=$!
        i=0
        while [ $i -lt 100 ] && ! [ -e /dev/name/local/guidance.tmr -a -e /dev/name/local/guidance.single -a -e /dev/name/local/guidance.bare ]; do
            sleep 0.1
            i=$((i + 1))
        done
        ./lander_sim -S $s -s $sc -p $PACE guidance.bare >sw.lb.log 2>&1 &
        ./lander_sim -S $s -s $sc -p $PACE guidance.single >sw.ls.log 2>&1 &
        ./lander_sim -S $s -s $sc -p $PACE guidance.tmr >sw.lt.log 2>&1 &
        downed sw.lt.log
        downed sw.lb.log
        downed sw.ls.log
        R=$(single_guidance_restarts sw.single.log)
        kill -KILL $B 2>/dev/null
        single_guidance_stop
        kill -TERM $P
        wait $P 2>/dev/null
        ST=$(grep '^tmr_proxy: stats' sw.proxy.log | tail -1)
        line tmr sw.lt.log "$(echo "$ST" | sed 's/.* restarts=\([0-9]*\) .*/\1/')" "$(echo "$ST" | sed 's/.* mode=\([A-Z_]*\) .*/\1/')"
        line single sw.ls.log "$R" -
        line bare sw.lb.log 0 -
        slay -f -Q -s SIGKILL lander_sim guidance_svc >/dev/null 2>&1
    done
    s=$((s + 1))
done
echo "sweep: done"
