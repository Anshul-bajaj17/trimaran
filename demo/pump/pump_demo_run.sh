#!/bin/sh
# pump_demo_run.sh [<seed>]: the five scenes of the infusion pump simulation, one after the other, on the
# QNX target, drawn by pump_dash in this terminal. Run it through "make demo-pump" on the build host
# (scripts/demo_pump.sh). PLAN.md 6.8. A simulation: not a medical device.
#
# The picture is 100 columns by 34 rows, and the terminal must be at least that large. Each scene starts by
# clearing the whole terminal; in a taller window the rows below the picture stay empty.
#
#   scene 1  no faults
#   scene 2  one flipped bit in the dose service's state; the service stays up
#   scene 3  a crash, and later a hang
#   scene 4  two faults that overlap
#   scene 5  one flipped bit of the prescribed volume, which no answer shows until late; the scrub is on
# Each scene starts both services afresh: on the left dose.single, one dose_svc, restarted if it dies
# (single_dose.sh, demo/restarter.c), and on the right dose.tmr, tmr_proxy in front of three replicas. Both get the same
# faults from the seed (pumpctl), and the same pump_sim runs against each, with the same seed.
#
# The seeds. Without an argument each scene runs the demo's seed for it (pumpctl -d <scene>): seed 1 for
# scenes 1, 3 and 4; for scene 2 the first seed in which the flipped bit, alone, ends in an over-infusion
# for a pump that has nothing to check its dose service; for scene 5 the first seed in which its flip, alone,
# ends in an over-infusion and changes no answer for at least 100 ticks (pump.h). Those seeds are chosen,
# so the captions of scenes 2 and 5 say how often such a run ends in an over-infusion: the counts come from
# pumpctl -n 1 200, worked out in the model for seeds 1 to 200 (pump_census()). With an argument every scene runs that seed. The caption bar
# shows the seed of the scene.
#
# The scrub is off in scenes 1 to 4: the protected group runs with the proxy's defaults. In scene 5 it runs
# with the scrub on, tmr_proxy -s 10, and the screen shows it (PLAN.md 6.8).
#
# Settings, from the environment, with the names and defaults of the lander's demo_run.sh:
#   DEMO_PACE      milliseconds per tick (default 40)
#   DEMO_LATE      a replica that the proxy restarts waits this many milliseconds before it registers its
#                  name, so that its restart can be seen (default 800). The service that is restarted alone does
#                  not wait
#   DEMO_DEADLINE  the proxy's request deadline in ms (default: the proxy's own default setting)
#   DEMO_HOLD      how long the last picture of a scene stays, in ms (default 3000)
#   DEMO_JSON      where the dash writes the stream of the graphical viewer (viewer/, PLAN.md 6.11):
#                  a file (default pdemo.stream.jsonl, made anew at the start), or "-" for standard
#                  output, in which case no picture is drawn. The record lines of each scene go into
#                  the stream too, as {"t":"record","line":...}
#   DEMO_SCENES    which scenes to run (default "1 2 3 4 5")
# Everything each program printed is kept in pdemo.*.log beside it; pdemo.record holds the seed, the
# faults and how each infusion ended, for the record.
cd "$(dirname "$0")" || exit 2
. ./single_dose.sh

ONE_SEED=$1
PACE=${DEMO_PACE:-40}
LATE=${DEMO_LATE:-800}
HOLD=${DEMO_HOLD:-3000}
STREAM=${DEMO_JSON:-pdemo.stream.jsonl}
SCENES=${DEMO_SCENES:-1 2 3 4 5}
DOPT=
[ -n "$DEMO_DEADLINE" ] && DOPT="-d $DEMO_DEADLINE"

seed_of() {
    if [ -n "$ONE_SEED" ]; then
        echo "$ONE_SEED"
    else
        ./pumpctl -d "$1"
    fi
}

# In how many of seeds 1 to 200 one flipped bit alone, as scene 2 and as scene 5 draw it, ends in an
# over-infusion for a pump that is run by that service with nothing to check it. From the model; the README
# gives the same counts from runs on the target (make sweep-pump with PUMP_SCENES=2, and 5).
CENSUS2=$(./pumpctl -n 1 200 | sed -n 's/^census: flip=scene2 .* over_infusion=\([0-9]*\) .*/\1/p')
CENSUS5=$(./pumpctl -n 1 200 | sed -n 's/^census: flip=scene5 .* over_infusion=\([0-9]*\) .*/\1/p')

# caption <scene> <seed>: at most 98 characters with a seed of one digit
caption() {
    case $1 in
    1) echo "Scene 1 of 5  seed $2  A simulated infusion. No faults: both pumps deliver the prescription." ;;
    2) echo "Scene 2 of 5  seed $2  A bit flips; the service stays up. Restart-only over-infused in $CENSUS2 of 200." ;;
    3) echo "Scene 3 of 5  seed $2  A crash, then a hang. The service is restarted with its count back at 0." ;;
    4) echo "Scene 4 of 5  seed $2  Two faults at once. The proxy will not guess; the pump stops with an alarm." ;;
    5) echo "Scene 5 of 5  seed $2  A hidden flip; the scrub finds it. Restart-only over-infused in $CENSUS5 of 200." ;;
    esac
}

# title <scene>: the scene's short title, for the viewer's header
title() {
    case $1 in
    1) echo "No faults" ;;
    2) echo "One flipped bit in the dose service" ;;
    3) echo "A crash, then a hang" ;;
    4) echo "Two faults at once" ;;
    5) echo "A flipped bit that no answer shows yet" ;;
    esac
}

# jrec: the lines on standard input as record lines of the viewer's stream
jrec() {
    sed 's/\\/\\\\/g; s/"/\\"/g; s/^/{"t":"record","line":"/; s/$/"}/' | if [ "$STREAM" = - ]; then cat; else cat >>"$STREAM"; fi
}

stop_all() {
    single_dose_stop
    slay -f -Q -s SIGKILL restarter pump_sim pump_dash tmr_proxy dose_svc >/dev/null 2>&1
}

waitfor() {
    wf_i=0
    while [ "$wf_i" -lt "$1" ]; do
        [ -e "/dev/name/local/$2" ] && return 0
        sleep 0.1
        wf_i=$((wf_i + 1))
    done
    return 1
}

scene() {
    SC=$1
    SEED=$(seed_of "$SC")
    OPTS=$(./pumpctl -o "$SEED" "$SC")
    R0=$(wc -l <pdemo.record)
    ./pumpctl "$SEED" "$SC" >>pdemo.record
    single_dose_start pdemo.single.$SC.log $OPTS || exit 1
    SOPT=
    [ "$SC" = 5 ] && SOPT="-s 10"
    ./tmr_proxy $DOPT $SOPT dose.tmr ./dose_svc $OPTS -L "$LATE" >pdemo.proxy.$SC.log 2>&1 &
    PX=$!
    if ! waitfor 100 dose.single || ! waitfor 100 dose.tmr; then
        echo "demo-pump: the services did not start; see pdemo.single.$SC.log and pdemo.proxy.$SC.log"
        stop_all
        exit 1
    fi
    ./pump_dash -j "$STREAM" -k "$SC:5:$SEED" -c "$(caption "$SC" "$SEED")" -T "$(title "$SC")" -P pdemo.proxy.$SC.log -B pdemo.single.$SC.log -H "$HOLD" &
    DASH=$!
    waitfor 50 pump_dash || { echo "demo-pump: pump_dash did not start"; stop_all; exit 1; }
    ./pump_sim -S "$SEED" -s "$SC" -p "$PACE" -D pump_dash -i 0 dose.single >pdemo.pump.single.$SC.log 2>&1 &
    ./pump_sim -S "$SEED" -s "$SC" -p "$PACE" -D pump_dash -i 1 dose.tmr >pdemo.pump.tmr.$SC.log 2>&1 &
    wait "$DASH"
    # The restart-only pump may still wait on a hung dose_svc: stop that first.
    single_dose_stop
    kill -TERM "$PX" 2>/dev/null
    wait "$PX" 2>/dev/null
    for L in pdemo.pump.single.$SC.log pdemo.pump.tmr.$SC.log; do
        grep '^pump_sim: service=.* outcome=' "$L" >>pdemo.record
    done
    echo "restarter: restarted dose.single $(single_dose_restarts pdemo.single.$SC.log) times" >>pdemo.record
    grep '^dose_svc: dose\.single started ' pdemo.single.$SC.log >>pdemo.record
    grep '^tmr_proxy: stats ' pdemo.proxy.$SC.log | tail -1 >>pdemo.record
    grep -h '^dose_svc: .* fault seed=' pdemo.single.$SC.log pdemo.proxy.$SC.log >>pdemo.record
    sed -n "$((R0 + 1)),\$p" pdemo.record | jrec
    stop_all
}

stop_all
[ "$STREAM" = - ] || : >"$STREAM"
{
    echo "demo-pump: a simulation; seeds=$(for S in $SCENES; do printf '%s:%s ' "$S" "$(seed_of "$S")"; done)(scene:seed) pace_ms=$PACE late_ms=$LATE ${DOPT:+deadline_ms=$DEMO_DEADLINE}"
    ./pumpctl -l
    ./pumpctl -n 1 200
    uname -a
} >pdemo.record
for S in $SCENES; do
    scene "$S"
done
# The dash writes no line feed after its picture, so that the picture does not move up at the end of a
# scene in a terminal of exactly 34 rows; the cursor is taken below it once, after the last scene.
printf '\n'
