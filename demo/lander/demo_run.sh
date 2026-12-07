#!/bin/sh
# demo_run.sh [<seed>]: the five scenes of the lander demo, one after the other, on the QNX target, drawn
# by dash in this terminal. Run it through "make demo" on the build host (scripts/demo.sh). PLAN.md 2.10.
#
# The picture is 100 columns by 34 rows, and the terminal must be at least that large. Each scene starts by
# clearing the whole terminal; in a taller window the rows below the picture stay empty.
#
#   scene 1  no faults
#   scene 2  one flipped bit in the guidance state; the service stays alive
#   scene 3  a crash, and later a hang
#   scene 4  two faults that overlap
#   scene 5  the supervised process is killed on both sides at one moment: on the left the single service,
#            on the right the proxy. The restarter starts the service again; the proxy runs under slm,
#            which our configuration (slm_proxy.sh) tells to start it again. The service comes back
#            without its state. The
#            proxy comes back, takes the state back from the replicas the dead proxy left, gives it to
#            three new ones, and the lander returns to a guidance that still has its state (tmr_proxy -k,
#            PLAN.md 13.13). Among the default scenes since decision 52 (PLAN.md 6.17.8), where the security
#            policy is in force: tmr_proxy -k does not run without it, so on an image without the policy the
#            default is scenes 1 to 4, and the record says why.
#            In this scene the proxy runs under an slm of its own with -k, both clients fly with -K (the
#            oracle for a service that may be started again, lander_sim.c), and the dash draws the proxy's
#            own restart (dash -K). In every scene the dash draws the proxy's row (decision 52, item b).
# Each scene starts both services afresh: on the left guidance.single, one guidance_svc, restarted if it dies
# (single_guidance.sh, demo/restarter.c), and on the right guidance.tmr, tmr_proxy in front of three replicas. Both
# get the same faults from the seed (faultctl), and the same lander_sim flies against each, with the same
# seed.
#
# The seeds. Without an argument each scene flies the demo's seed for it (faultctl -d <scene>, demo_seed()
# in lander_model.c): seed 1 for scenes 1, 3 and 4, and for scene 2 the first seed in which one flipped
# bit crashes a lander that has nothing to check its guidance, before a descent without faults would have
# ended (lander.h says why the earlier crashes, which come after a long climb, are passed over). That
# seed is chosen, so the caption of scene 2 says how often such a run ends in a crash: the count comes
# from faultctl -n 1 200, worked out in the model for seeds 1 to 200 (flip_census()). With an argument every scene flies that seed. The caption bar
# shows the seed of the scene.
#
# Settings, from the environment:
#   DEMO_PACE      milliseconds per tick (default 40)
#   DEMO_LATE      a replica that the proxy restarts waits this many milliseconds before it registers its
#                  name, so that its restart can be seen (default 800). The service that is restarted alone does
#                  not wait: restart-only gets the shortest gap it can have
#   DEMO_DEADLINE  the proxy's request deadline in ms (default: the proxy's own default setting)
#   DEMO_HOLD      how long the last picture of a scene stays, in ms (default 3000)
#   DEMO_JSON      where the dash writes the stream of the graphical viewer (viewer/, PLAN.md 6.11):
#                  a file (default demo.stream.jsonl, made anew at the start), or "-" for standard
#                  output, in which case no picture is drawn. The record lines of each scene go into
#                  the stream too, as {"t":"record","line":...}
#   DEMO_SCENES    which scenes to run (default "1 2 3 4 5", or "1 2 3 4" where no security policy is in force)
#   DEMO_KILL_AT   scene 5: the tick after which both supervised processes are killed (default 150)
# Everything each program printed is kept in demo.*.log beside it; demo.record holds the seed, the faults
# and how each lander came down, for the record.
cd "$(dirname "$0")" || exit 2
. ./single_guidance.sh
. ./slm_proxy.sh

ONE_SEED=$1
PACE=${DEMO_PACE:-40}
LATE=${DEMO_LATE:-800}
HOLD=${DEMO_HOLD:-3000}
STREAM=${DEMO_JSON:-demo.stream.jsonl}
# The fifth scene needs the security policy (above); policy_probe is the tests' look at it (tests/target/lib.sh).
NO5=
if [ -n "$DEMO_SCENES" ]; then
    SCENES=$DEMO_SCENES
elif ./policy_probe id 2>/dev/null | grep -q '^policy_probe: policy=yes '; then
    SCENES="1 2 3 4 5"
else
    SCENES="1 2 3 4"
    NO5="demo: scene 5 is left out: no security policy is in force on this target, and tmr_proxy -k does not run without one (make image builds the image with it)"
fi
# "of 4" in the captions, or "of 5" when the fifth scene is among those that are run
OF=4
case " $SCENES " in *" 5 "*) OF=5 ;; esac
DOPT=
[ -n "$DEMO_DEADLINE" ] && DOPT="-d $DEMO_DEADLINE"

# seed_of <scene>: the seed that scene flies
seed_of() {
    if [ -n "$ONE_SEED" ]; then
        echo "$ONE_SEED"
    else
        ./faultctl -d "$1"
    fi
}

# In how many of seeds 1 to 200 one flipped bit alone, as scene 2 draws it, crashes a lander that flies by
# that guidance with nothing to check it. From the model; the README gives the same count from runs on the
# target (make sweep).
CENSUS=$(./faultctl -n 1 200 | sed -n 's/^census: flip=scene2 .* crashed=\([0-9]*\) .*/\1/p')

# caption <scene> <seed>: at most 98 characters
caption() {
    case $1 in
    1) echo "Scene 1 of $OF  seed $2  No faults. Both landers fly the same guidance, and both land softly." ;;
    2) echo "Scene 2 of $OF  seed $2  A bit flips; the service stays up. Restart-only crashed in $CENSUS of 200 runs." ;;
    3) echo "Scene 3 of $OF  seed $2  A crash, then a hang. The service is restarted without its state." ;;
    4) echo "Scene 4 of $OF  seed $2  Two faults at once. The proxy will not guess; the lander falls back." ;;
    5) echo "Scene 5 of $OF  seed $2  Both supervised processes killed. The proxy takes the state back." ;;
    esac
}

# title <scene>: the scene's short title, for the viewer's header
title() {
    case $1 in
    1) echo "No faults" ;;
    2) echo "One flipped bit in the guidance service" ;;
    3) echo "A crash, then a hang" ;;
    4) echo "Two faults at once" ;;
    5) echo "The proxy is killed" ;;
    esac
}

# jrec: the lines on standard input as record lines of the viewer's stream
jrec() {
    sed 's/\\/\\\\/g; s/"/\\"/g; s/^/{"t":"record","line":"/; s/$/"}/' | if [ "$STREAM" = - ]; then cat; else cat >>"$STREAM"; fi
}

stop_all() {
    slm_proxy_stop
    single_guidance_stop
    slay -f -Q -s SIGKILL restarter lander_slm lander_sim dash tmr_proxy guidance_svc >/dev/null 2>&1
}

# voted: the requests the protected group has decided, from its status device; empty while there is none
voted() {
    sed -n 's/^voted=//p' /dev/tmr/guidance.tmr/status 2>/dev/null
}

# scene5: both supervised processes are killed at one moment: the restarter starts the service again; the proxy
# runs under slm, configured to start it again
scene5() {
    SC=5
    SEED=$(seed_of 1)
    KILL_AT=${DEMO_KILL_AT:-150}
    R0=$(wc -l <demo.record)
    echo "demo: scene=5 seed=$SEED no fault is planted in a service; after tick $KILL_AT the single service of guidance.single and the proxy of guidance.tmr are killed with SIGKILL by this script; the restarter starts the service again, and the proxy runs under slm, configured to start it again" >>demo.record
    rm -f demo.keep.record
    single_guidance_start demo.single.5.log -S "$SEED" || exit 1
    slm_proxy_start demo.proxy.5.log -k "$PWD/demo.keep.record" $DOPT guidance.tmr "$PWD/guidance_svc" -S "$SEED" -L "$LATE" || exit 1
    if ! waitfor 100 guidance.single || ! waitfor 100 guidance.tmr; then
        echo "demo: the services did not start; see demo.single.5.log, slm.proxy.log and demo.proxy.5.log"
        stop_all
        exit 1
    fi
    ./dash -K -j "$STREAM" -k "5:$OF:$SEED" -c "$(caption 5 "$SEED")" -T "$(title 5)" -P demo.proxy.5.log -B demo.single.5.log -H "$HOLD" &
    DASH=$!
    waitfor 50 dash || { echo "demo: dash did not start"; stop_all; exit 1; }
    ./lander_sim -K -S "$SEED" -s 5 -p "$PACE" -D dash -i 0 guidance.single >demo.lander.single.5.log 2>&1 &
    ./lander_sim -K -S "$SEED" -s 5 -p "$PACE" -D dash -i 1 guidance.tmr >demo.lander.tmr.5.log 2>&1 &
    K_I=0
    while [ "$K_I" -lt 3000 ]; do
        V=$(voted)
        [ "${V:-0}" -ge "$KILL_AT" ] && break
        sleep 0.02
        K_I=$((K_I + 1))
    done
    SVC_PID=$(sed -n 's/^guidance_svc: guidance\.single started pid=//p' demo.single.5.log | tail -1)
    PROXY_PID=$(pidin -P tmr_proxy -F '%a' | sed -n 2p | tr -d ' ')
    kill -KILL $SVC_PID $PROXY_PID
    echo "demo: scene=5 killed with SIGKILL when the group had decided ${V:-0} requests: the service of guidance.single (pid $SVC_PID) and the proxy of guidance.tmr (pid $PROXY_PID)" >>demo.record
    wait "$DASH"
    for L in demo.lander.single.5.log demo.lander.tmr.5.log; do
        grep '^lander_sim: .* oracle=' "$L" >>demo.record
        grep '^lander_sim: service=.* outcome=' "$L" >>demo.record
    done
    echo "restarter: restarted guidance.single $(single_guidance_restarts demo.single.5.log) times" >>demo.record
    echo "demo: the proxy of guidance.tmr started $(slm_proxy_starts demo.proxy.5.log) times under slm (its log)" >>demo.record
    grep -E '^tmr_proxy: (keep: start=|takeover: (survivor|verdict|committed)|takeover completed)' demo.proxy.5.log >>demo.record
    slm_proxy_stop
    single_guidance_stop
    sleep 0.5
    grep '^tmr_proxy: stats ' demo.proxy.5.log | tail -1 >>demo.record
    sed -n "$((R0 + 1)),\$p" demo.record | jrec
    stop_all
}

# waitfor <tenths of a second> <name>: true once /dev/name/local/<name> exists
waitfor() {
    wf_i=0
    while [ "$wf_i" -lt "$1" ]; do
        [ -e "/dev/name/local/$2" ] && return 0
        sleep 0.1
        wf_i=$((wf_i + 1))
    done
    return 1
}

# scene <n>
scene() {
    SC=$1
    SEED=$(seed_of "$SC")
    OPTS=$(./faultctl -o "$SEED" "$SC")
    R0=$(wc -l <demo.record)
    ./faultctl "$SEED" "$SC" >>demo.record
    single_guidance_start demo.single.$SC.log $OPTS || exit 1
    ./tmr_proxy $DOPT guidance.tmr ./guidance_svc $OPTS -L "$LATE" >demo.proxy.$SC.log 2>&1 &
    if ! waitfor 100 guidance.single || ! waitfor 100 guidance.tmr; then
        echo "demo: the services did not start; see demo.single.$SC.log and demo.proxy.$SC.log"
        stop_all
        exit 1
    fi
    ./dash -j "$STREAM" -k "$SC:$OF:$SEED" -c "$(caption "$SC" "$SEED")" -T "$(title "$SC")" -P demo.proxy.$SC.log -B demo.single.$SC.log -H "$HOLD" &
    DASH=$!
    waitfor 50 dash || { echo "demo: dash did not start"; stop_all; exit 1; }
    ./lander_sim -S "$SEED" -s "$SC" -p "$PACE" -D dash -i 0 guidance.single >demo.lander.single.$SC.log 2>&1 &
    ./lander_sim -S "$SEED" -s "$SC" -p "$PACE" -D dash -i 1 guidance.tmr >demo.lander.tmr.$SC.log 2>&1 &
    wait "$DASH"
    # The restart-only lander may still wait on a hung guidance_svc: stop that first.
    single_guidance_stop
    kill -TERM "$(pidin -P tmr_proxy -F '%a' | sed -n 2p)" 2>/dev/null
    sleep 0.5
    for L in demo.lander.single.$SC.log demo.lander.tmr.$SC.log; do
        grep '^lander_sim: service=.* outcome=' "$L" >>demo.record
    done
    echo "restarter: restarted guidance.single $(single_guidance_restarts demo.single.$SC.log) times" >>demo.record
    grep '^tmr_proxy: stats ' demo.proxy.$SC.log | tail -1 >>demo.record
    grep -h '^guidance_svc: .* fault seed=' demo.single.$SC.log demo.proxy.$SC.log >>demo.record
    sed -n "$((R0 + 1)),\$p" demo.record | jrec
    stop_all
}

stop_all
[ "$STREAM" = - ] || : >"$STREAM"
{
    echo "demo: seeds=$(for S in $SCENES; do printf '%s:%s ' "$S" "$(seed_of "$S")"; done)(scene:seed) pace_ms=$PACE late_ms=$LATE ${DOPT:+deadline_ms=$DEMO_DEADLINE}"
    [ -n "$NO5" ] && echo "$NO5"
    ./faultctl -l
    ./faultctl -n 1 200
    uname -a
} >demo.record
for S in $SCENES; do
    if [ "$S" = 5 ]; then
        scene5
    else
        scene "$S"
    fi
done
# The dash writes no line feed after its picture, so that the picture does not move up at the end of a
# scene in a terminal of exactly 34 rows; the cursor is taken below it once, after the last scene.
printf '\n'
