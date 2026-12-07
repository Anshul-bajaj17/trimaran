#!/bin/sh
# S20: the proxy ends while a replica owes it an answer. Added after the
# review of stage 4.
#
# When the proxy ends, because it is told to or because it gives up, one of
# its worker threads may be in MsgSend() to a replica: a request or a control
# message is out. Our shutdown stops the replicas; the worker may then return
# from MsgSend() while the proxy is taking itself apart, and its report to the
# voter fail. The thread must then keep still. With defect D10 planted the
# worker called the failed report fatal, logged a fatal line and began a
# second shutdown beside the first.
#
#   part 1  a replica pauses inside a request, the worker of its slot is
#           REPLY-blocked on it, and the proxy gets SIGTERM. For each slot,
#           S20_RUNS times (default 3), because the thread and the shutdown
#           run side by side and how they meet is not the same every time
#   part 2  the same with a control message: a healthy replica hangs inside
#           GET_STATE during a resync, and the proxy gets SIGTERM
# The deadlines are 30 s in both parts, so that no deadline removes the
# replica first.
#
# Passes when, every time,
#   - the worker was seen REPLY-blocked on the replica before the signal
#   - the proxy ends with exit status 0 and prints its statistics
#   - its log has no "fatal" line, on its output or in slog2
#   - no counter_svc process is left, and the service name and the status
#     device are gone
#   - the client saw no wrong answer
cd "$(dirname "$0")" || exit 2
. ./lib.sh

RUNS=${S20_RUNS:-3}
kill_leftovers

# blocked_on <slot> <pid>: the proxy's worker thread of that slot is REPLY-blocked on that process
blocked_on() {
    pidin -P tmr_proxy -F '%h %J %B' 2>/dev/null | grep -q "worker$1  *REPLY  *$2 *\$"
}

# stopped_clean <client log>: the proxy has been stopped with stop_proxy. Checks how it ended.
stopped_clean() {
    check "proxy exit status 0 (it is $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    check "the proxy printed its statistics on the way out" [ -n "$STATS" ]
    sc_out=$(grep '^tmr_proxy: fatal' "$PLOG" | head -1)
    check "no fatal line in the proxy's output ($sc_out)" [ -z "$sc_out" ]
    # The log may still hold lines of proxies that have ended; this proxy's lines carry its pid.
    sc_slog=$(slog2info -b tmr_proxy 2>&1 | grep " tmr_proxy\.$PROXY " | grep ' fatal: ' | head -1 | sed 's/  */ /g')
    check "no fatal line of this proxy in slog2 ($sc_slog)" [ -z "$sc_slog" ]
    wait_until 30 svc_count_is 0
    check "no counter_svc process is left ($(svc_processes))" svc_count_is 0
    check "the service name is gone" [ ! -e /dev/name/local/$SERVICE ]
    check "the status device is gone" [ ! -e "$STATUS" ]
    client_counts "$1"
    check "the client saw no wrong answer ($(grep '^counter_client: requests=' "$1" | tail -1))" [ "${C_WRONG:-1}" -eq 0 ]
}

for SLOT in 0 1 2; do
    RUN=0
    while [ $RUN -lt "$RUNS" ]; do
        RUN=$((RUN + 1))
        echo "== S20 part 1: SIGTERM while the replica in slot $SLOT is inside a request (run $RUN of $RUNS) =="
        start_proxy s20.proxy.1.$SLOT.$RUN.log -d 30000 -- -f ".r$SLOT.:pause:20" || finish S20
        CLOG=s20.client.1.$SLOT.$RUN.log
        ./counter_client $SERVICE 100 >"$CLOG" 2>&1 &
        CLIENT=$!
        wait_until 100 grep -q 'pausing in request 20$' "$PLOG" || bad "the replica did not reach request 20"
        VICTIM=$(replica_pid $SLOT)
        if wait_until 50 blocked_on $SLOT "$VICTIM"; then
            ok "pidin shows worker$SLOT waiting on the replica (pid $VICTIM)"
        else
            bad "pidin did not show worker$SLOT waiting on the replica (pid $VICTIM)"
        fi
        stop_proxy
        wait_client $CLIENT 100
        stopped_clean "$CLOG"
        kill_leftovers
    done
done

RUN=0
while [ $RUN -lt "$RUNS" ]; do
    RUN=$((RUN + 1))
    echo "== S20 part 2: SIGTERM while a healthy replica is inside GET_STATE (run $RUN of $RUNS) =="
    start_proxy s20.proxy.2.$RUN.log -d 30000 -R 30000 -- -f ".r1.:hangget:1" || finish S20
    CLOG=s20.client.2.$RUN.log
    ./counter_client -w 2000 $SERVICE 2000 >"$CLOG" 2>&1 &
    CLIENT=$!
    wait_until 100 grep -q '^progress 100$' "$CLOG" || bad "the client did not reach request 100"
    inject kill 0
    wait_until 100 grep -q '^counter_svc: counter.r1.g1 hanging inside GET_STATE$' "$PLOG" \
        || bad "the replica in slot 1 did not hang inside GET_STATE (resync_step=$(dstat resync_step))"
    VICTIM=$(replica_pid 1)
    if wait_until 50 blocked_on 1 "$VICTIM"; then
        ok "pidin shows worker1 waiting on the replica (pid $VICTIM) that owes its state; resync_step=$(dstat resync_step)"
    else
        bad "pidin did not show worker1 waiting on the replica (pid $VICTIM)"
    fi
    stop_proxy
    wait_client $CLIENT 100
    stopped_clean "$CLOG"
    kill_leftovers
done
finish S20
