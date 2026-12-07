#!/bin/sh
# sweep_pump.sh [<N>]: scenes 2 to 5 of the infusion pump simulation for seeds 1 to N (default 20), in all
# three configurations, as S25 runs them (paced at 10 ms a tick; a replica that the proxy restarts waits
# 300 ms before it registers its name). No dash. Run it through scripts/run_pump_sweep.sh (make sweep-pump),
# which keeps the transcript and adds the table; or on the target after make deploy:
# sh /tmp/tmr/sweep_pump.sh 20. PLAN.md 6.8.
#
# It is not a test. It says what happened for every seed and every configuration, whatever that was:
#   limits: ...                    once, from pumpctl -l
#   pump: seed=<s> scene=<n> config=tmr|single|bare flip_bit=<b or ->
#         outcome=DELIVERED_AS_PRESCRIBED|UNDER_INFUSION|OVER_INFUSION|STOPPED_WITH_ALARM (by the limits of pump.h)
#         delivered_ul=<v> max_rate_ul=<r> wrong=<w> refused=<r> alarm_tick=<t> finished=<0|1> capped=<0|1>
#         restarts=<n> mode=<the group's mode at the end, or -> hash=<trajectory hash>
#   delivered_ul is the true volume given: a pump that passes the over-infusion limit runs on until its
#   service stops it. capped=1: the simulation ended the run at three times the prescription (pump.h).
#   tmr   tmr_proxy in front of three replicas; restarts are replicas the proxy brought back
#   single  one dose_svc, restarted if it dies (demo/restarter.c); restarts are the restarter's
#   bare  one dose_svc that nobody restarts
# The three pumps of a run run at once, with the same seed and the same faults.
# PUMP_SCENES picks the scenes (default "2 3 4 5"). PUMP_SCENES=2 (or 5) with N=200 is the count behind
# the caption of scene 2 (or 5): one flipped bit alone, for seeds 1 to 200. In scene 5 the protected group
# runs with the scrub on, -s 10, as in the demo.
cd "$(dirname "$0")" || exit 2
. ./single_dose.sh
N=${1:-20}
PACE=${SWEEP_PACE:-10}
SCENES=${PUMP_SCENES:-2 3 4 5}

clean() {
    single_dose_stop
    slay -f -Q -s SIGKILL pump_sim tmr_proxy dose_svc pump_dash >/dev/null 2>&1
}

# val <log> <key>
val() {
    grep '^pump_sim: service=.* outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# line <config> <log> <restarts> <mode>
line() {
    echo "pump: seed=$s scene=$sc config=$1 flip_bit=$BIT outcome=$(ov=$(val "$2" outcome); echo "${ov:-NOT_ENDED}") delivered_ul=$(val "$2" delivered_ul) max_rate_ul=$(val "$2" max_rate_ul) wrong=$(val "$2" wrong) refused=$(val "$2" refused) alarm_tick=$(val "$2" alarm_tick) finished=$(val "$2" finished) capped=$(val "$2" capped) restarts=$3 mode=$4 hash=$(val "$2" hash)"
}

# ended <log>: waits up to 120 s for a pump to say how its infusion ended (the longest run is one that
# goes to the limit on ticks: 13 s at 10 ms a tick)
ended() {
    i=0
    while [ $i -lt 1200 ] && ! grep -q 'outcome=' "$1"; do
        sleep 0.1
        i=$((i + 1))
    done
}

clean
uname -a
./pumpctl -l
echo "pump sweep: seeds 1 to $N, scenes $SCENES, pace_ms=$PACE"
s=1
while [ $s -le $N ]; do
    for sc in $SCENES; do
        O=$(./pumpctl -o $s $sc)
        BIT=$(./pumpctl $s $sc | sed -n 's/.*kind=flip slot=0 bit=\([0-9]*\).*/\1/p')
        [ -n "$BIT" ] || BIT=-
        ./dose_svc -B $O dose.bare >pw.bare.log 2>&1 &
        B=$!
        single_dose_start pw.single.log $O || exit 1
        SOPT=
        [ "$sc" = 5 ] && SOPT="-s 10"
        ./tmr_proxy $SOPT dose.tmr ./dose_svc $O -L 300 >pw.proxy.log 2>&1 &
        P=$!
        i=0
        while [ $i -lt 100 ] && ! [ -e /dev/name/local/dose.tmr -a -e /dev/name/local/dose.single -a -e /dev/name/local/dose.bare ]; do
            sleep 0.1
            i=$((i + 1))
        done
        ./pump_sim -S $s -s $sc -p $PACE dose.bare >pw.pb.log 2>&1 &
        ./pump_sim -S $s -s $sc -p $PACE dose.single >pw.ps.log 2>&1 &
        ./pump_sim -S $s -s $sc -p $PACE dose.tmr >pw.pt.log 2>&1 &
        ended pw.pt.log
        ended pw.pb.log
        ended pw.ps.log
        # The restarter starts a crashed service again at once; give it the moment it needs to say so.
        sleep 0.3
        R=$(single_dose_restarts pw.single.log)
        kill -KILL $B 2>/dev/null
        single_dose_stop
        kill -TERM $P
        wait $P 2>/dev/null
        ST=$(grep '^tmr_proxy: stats' pw.proxy.log | tail -1)
        line tmr pw.pt.log "$(echo "$ST" | sed 's/.* restarts=\([0-9]*\) .*/\1/')" "$(echo "$ST" | sed 's/.* mode=\([A-Z_]*\) .*/\1/')"
        line single pw.ps.log "$R" -
        line bare pw.pb.log 0 -
        slay -f -Q -s SIGKILL pump_sim dose_svc >/dev/null 2>&1
    done
    s=$((s + 1))
done
echo "pump sweep: done"
