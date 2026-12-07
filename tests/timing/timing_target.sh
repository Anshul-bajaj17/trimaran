#!/bin/sh
# One run of tmr_timing on the QNX target (TIMING.md), in the directory that holds the programs.
# Started by scripts/run_timing.sh, which holds the VM's lock and copies this file there.
#
#   timing_target.sh added <pairs> <warm-up pairs>
#       tmr_proxy with three counter_svc replicas as the group "timing", and one counter_svc -B running
#       alone as "timing.direct"; tmr_timing added sends to the two in turn
#   timing_target.sh fault <faults> <state padding bytes, 0 for none> <poll us> <settle requests> <seed>
#       tmr_proxy with three counter_svc [-p <bytes>] replicas; tmr_timing fault kills one replica at a time
#
# Both run the proxy with its default settings. Prints what tmr_timing prints, then the statistics line the
# proxy prints when it is stopped. Leaves nothing running and removes the logs it made, unless the run
# failed. Exit status: tmr_timing's, or 1 if the group did not form.
cd "$(dirname "$0")" || exit 2
GROUP=timing
PLOG=timing.proxy.log
DLOG=timing.direct.log

leftovers() {
    slay -f -Q -s SIGKILL tmr_timing tmr_proxy counter_svc >/dev/null 2>&1
}

# wait_for <tenths of a second> <command...>: true as soon as the command succeeds
wait_for() {
    wf_n=$1
    shift
    wf_i=0
    while [ "$wf_i" -lt "$wf_n" ]; do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.1
        wf_i=$((wf_i + 1))
    done
    return 1
}

triplex() {
    grep -q '^mode=TRIPLEX$' /dev/tmr/$GROUP/status
}

give_up() {
    echo "timing_target: $1"
    tail -20 $PLOG
    leftovers
    exit 1
}

leftovers
rm -f $PLOG $DLOG
MODE=$1
shift
case $MODE in
added)
    ./tmr_proxy $GROUP ./counter_svc >$PLOG 2>&1 &
    ;;
fault)
    if [ "$2" -gt 0 ]; then
        ./tmr_proxy $GROUP ./counter_svc -p "$2" >$PLOG 2>&1 &
    else
        ./tmr_proxy $GROUP ./counter_svc >$PLOG 2>&1 &
    fi
    ;;
*)
    echo "usage: timing_target.sh added <pairs> <warm-up> | fault <faults> <pad> <poll us> <settle> <seed>"
    exit 2
    ;;
esac
PROXY=$!
wait_for 100 triplex || give_up "the group $GROUP did not become TRIPLEX"

if [ "$MODE" = added ]; then
    ./counter_svc -B $GROUP.direct >$DLOG 2>&1 &
    DIRECT=$!
    wait_for 100 test -e /dev/name/local/$GROUP.direct || give_up "counter_svc -B did not attach $GROUP.direct"
    ./tmr_timing added -r -w "$2" $GROUP $GROUP.direct "$1"
    rc=$?
    kill -TERM $DIRECT 2>/dev/null
    wait $DIRECT 2>/dev/null
else
    ./tmr_timing fault -r -i "$3" -s "$4" -S "$5" $GROUP "$1"
    rc=$?
fi
kill -TERM $PROXY 2>/dev/null
wait $PROXY
grep '^tmr_proxy: stats ' $PLOG | tail -1
leftovers
if [ "$rc" -eq 0 ]; then
    rm -f $PLOG $DLOG
else
    echo "timing_target: tmr_timing exit status $rc; the proxy's log is kept in $PWD/$PLOG"
fi
exit $rc
