# single_dose.sh: to be sourced. Runs one dose_svc under the demos' restarter (demo/restarter.c) as the
# restart-only pump's dose service of the infusion pump simulation: the name dose.single, one service,
# restarted if it dies. The same as demo/lander/single_guidance.sh for the lander, with names of its own.
#
#   single_dose_start <service log> [dose_svc options...]
#   single_dose_stop
#   single_dose_restarts <service log>     how often the service was started again
SINGLED_PID=

single_dose_start() {
    sd_log=$1
    shift
    : >"$sd_log"
    ./restarter "$PWD/dose_svc" -B "$@" dose.single >>"$sd_log" 2>&1 &
    SINGLED_PID=$!
}

# Stops the restarter first: while it runs, a service that is killed is started again. The restarter stops the
# service (SIGTERM, and SIGKILL after three seconds) and then ends.
single_dose_stop() {
    if [ -n "$SINGLED_PID" ] && [ -e "/proc/$SINGLED_PID" ]; then
        kill -TERM "$SINGLED_PID" 2>/dev/null
        sd_i=0
        while [ "$sd_i" -lt 40 ] && [ -e "/proc/$SINGLED_PID" ]; do
            sleep 0.1
            sd_i=$((sd_i + 1))
        done
    fi
    slay -f -Q -s SIGKILL restarter >/dev/null 2>&1
    SINGLED_PID=
    # A service the restarter could not stop, because it was killed itself: the last one that said it had started.
    if [ -n "$sd_log" ] && [ -f "$sd_log" ]; then
        sd_pid=$(sed -n 's/^dose_svc: dose\.single started pid=\([0-9]*\).*/\1/p' "$sd_log" | tail -1)
        [ -n "$sd_pid" ] && [ -e "/proc/$sd_pid" ] && kill -KILL "$sd_pid" 2>/dev/null
    fi
    return 0
}

single_dose_restarts() {
    sd_n=$(grep -c '^dose_svc: dose\.single started pid=' "$1")
    [ "$sd_n" -gt 0 ] && sd_n=$((sd_n - 1))
    echo "$sd_n"
}
