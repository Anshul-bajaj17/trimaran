# single_guidance.sh: to be sourced. Runs one guidance_svc under the demos' restarter (demo/restarter.c) as
# the restart-only lander's guidance: the name guidance.single, one service, restarted if it dies.
#
#   single_guidance_start <service log> [guidance_svc options...]
#   single_guidance_stop
#   single_guidance_restarts <service log>     how often the service was started again
#
# The restarter starts the service and, whenever its process ends, starts it again with the same arguments: a
# new process with a new state. It does not look for a service that hangs, or one that answers wrongly. That is
# what "restart-only" means in the comparison. The service's output and the restarter's go to the log.
SINGLE_PID=

single_guidance_start() {
    sg_log=$1
    shift
    : >"$sg_log"
    ./restarter "$PWD/guidance_svc" -B "$@" guidance.single >>"$sg_log" 2>&1 &
    SINGLE_PID=$!
}

# Stops the restarter first: while it runs, a service that is killed is started again. The restarter stops the
# service (SIGTERM, and SIGKILL after three seconds) and then ends.
single_guidance_stop() {
    if [ -n "$SINGLE_PID" ] && [ -e "/proc/$SINGLE_PID" ]; then
        kill -TERM "$SINGLE_PID" 2>/dev/null
        sg_i=0
        while [ "$sg_i" -lt 40 ] && [ -e "/proc/$SINGLE_PID" ]; do
            sleep 0.1
            sg_i=$((sg_i + 1))
        done
    fi
    slay -f -Q -s SIGKILL restarter >/dev/null 2>&1
    SINGLE_PID=
    # A service the restarter could not stop, because it was killed itself: the last one that said it had started.
    if [ -n "$sg_log" ] && [ -f "$sg_log" ]; then
        sg_pid=$(sed -n 's/^guidance_svc: guidance\.single started pid=//p' "$sg_log" | tail -1)
        [ -n "$sg_pid" ] && [ -e "/proc/$sg_pid" ] && kill -KILL "$sg_pid" 2>/dev/null
    fi
    return 0
}

single_guidance_restarts() {
    sg_n=$(grep -c '^guidance_svc: guidance\.single started pid=' "$1")
    [ "$sg_n" -gt 0 ] && sg_n=$((sg_n - 1))
    echo "$sg_n"
}
