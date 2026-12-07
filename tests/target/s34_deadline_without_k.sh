#!/bin/sh
# S34: without -k, the request deadline and the workers do what they do on main (decision 55, PLAN.md
# 6.17.14). Added on 27 November 2026.
#
# With -k the voter takes, at a deadline, the answers that the workers had noted in time before their DONE
# pulses came (007a61a and d36225e; S31 parts 10 and 11). Without -k it does not, as on main: a replica whose
# worker's DONE pulse has not come by the deadline is late and is taken out, and the voter gives no request's
# entry to another request before every DONE pulse of it is in. The test hook TMR_TEST_WORKER_HOLD (it needs
# -X) holds a worker after the answer of its replica is in the request's entry and before its DONE pulse,
# past the request deadline, which is 100 ms here as by default.
#
#   part 1  the worker of slot 0 is held 120 ms at seq 300: slot 0 is taken out as late at that request,
#           as on main, and repaired; every answer the client is given is right
#   part 2  the workers of slots 0 and 1 are held so (the review's third addendum, E8, here without -k): both
#           are taken out as late at that request, and the group refuses it and enters SAFE_STOP, as on
#           main; no answer the client is given is wrong
#   part 3  the same variable, and no -X: nothing is held and nothing is taken out
#
# S34_ONLY=<part>,... runs single parts.
TMR_TEST_LIMIT=300
cd "$(dirname "$0")" || exit 2
. ./lib.sh

only() {
    [ -z "${S34_ONLY:-}" ] && return 0
    case ",$S34_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

HELD='^tmr_proxy: test: the worker of slot [012] is held 120 ms after the answer of its replica to seq 300, before its DONE pulse$'

# run_held <part> <hold> [tmr_proxy options...]: a proxy without -k, the hook set to <hold>, one client
# that sends 600 ADDs to its own field. Returns 1 if the proxy did not start.
run_held() {
    rh_part=$1
    TMR_TEST_WORKER_HOLD=$2
    export TMR_TEST_WORKER_HOLD
    shift 2
    kill_leftovers
    start_proxy s34.proxy.$rh_part.log "$@"
    rh_rc=$?
    unset TMR_TEST_WORKER_HOLD
    [ $rh_rc -eq 0 ] || return 1
    bounded 900 ./counter_client -u 0:20 $SERVICE 600 >s34.client.$rh_part.log 2>&1
    grep '^counter_client: request .* wrong' s34.client.$rh_part.log | head -5 | sed 's/^/  | /'
    grep -E '^tmr_proxy: (fault|test): ' "$PLOG" | sed 's/^/  | /'
    client_counts s34.client.$rh_part.log
    return 0
}

if only 1; then
    echo "== S34 part 1: without -k, one worker held past the deadline after its answer: its replica is late, as on main =="
    if run_held 1 300:0:120 -X; then
        expect_log_count "the worker of slot 0 was held where the test asked" "$HELD" 1
        expect_log "slot 0 was taken out as late at that request, as on main" \
            '^tmr_proxy: fault: slot=0 gen=[0-9]+ pid=[0-9]+ kind=timeout seq=300 '
        expect_log_count "no other replica was taken out" '^tmr_proxy: fault: ' 1
        expect_log_count "no DONE pulse matched no open job" '^tmr_proxy: ignored a DONE pulse' 0
        check "the client: every one of its 600 requests answered right ($(grep '^counter_client: requests=' s34.client.1.log | tail -1))" \
            grep -q '^counter_client: requests=600 correct=600 wrong=0 errors=0$' s34.client.1.log
        wait_until 100 dstat_is mode TRIPLEX || bad "slot 0 was not repaired within 10 s (mode=$(dstat mode))"
        expect_dstat faults_detected 1
        expect_totals 600
        stop_proxy
    fi
    kill_leftovers
fi

if only 2; then
    echo "== S34 part 2: without -k, two workers held so: both replicas are late, the group refuses and stops, as on main; no answer is wrong =="
    if run_held 2 300:01:120 -X; then
        expect_log_count "the workers of slots 0 and 1 were held where the test asked" "$HELD" 2
        expect_log_count "slots 0 and 1 were taken out as late at that request, as on main" \
            '^tmr_proxy: fault: slot=[01] gen=[0-9]+ pid=[0-9]+ kind=timeout seq=300 ' 2
        expect_log_count "no other replica was taken out" '^tmr_proxy: fault: ' 2
        expect_log_count "no DONE pulse matched no open job" '^tmr_proxy: ignored a DONE pulse' 0
        check "the client: no answer was wrong (sent=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" \
            [ "${C_SENT:-0}" -eq 600 -a "${C_WRONG:-1}" -eq 0 ]
        check "the client: the request that the two late replicas owed and every one after it were refused (correct=$C_CORRECT errors=$C_ERRORS)" \
            [ "${C_ERRORS:-0}" -gt 0 -a $((${C_CORRECT:-0} + ${C_ERRORS:-0})) -eq 600 ]
        expect_dstat mode SAFE_STOP
        stop_proxy
    fi
    kill_leftovers
fi

if only 3; then
    echo "== S34 part 3: the same variable without -X: nothing is held =="
    if run_held 3 300:0:120; then
        expect_log_count "no worker was held" "$HELD" 0
        expect_log_count "no replica was taken out" '^tmr_proxy: fault: ' 0
        check "the client: every one of its 600 requests answered right ($(grep '^counter_client: requests=' s34.client.3.log | tail -1))" \
            grep -q '^counter_client: requests=600 correct=600 wrong=0 errors=0$' s34.client.3.log
        expect_dstat faults_detected 0
        expect_dstat mode TRIPLEX
        expect_totals 600
        stop_proxy
    fi
    kill_leftovers
fi

if only 4; then
    echo "== S34 part 4: with -k, a worker held 1300 ms after its answer keeps intake closed past the guard's limit (800 ms) but inside the limit plus one second of grace: the proxy must go on serving =="
    kill_leftovers
    S34_REC=/tmp/s34k.$$
    rm -rf "$S34_REC"
    mkdir -p "$S34_REC"
    chmod 755 "$S34_REC"
    TMR_TEST_WORKER_HOLD=300:0:1300
    export TMR_TEST_WORKER_HOLD
    start_proxy s34.proxy.4.log -d 100 -R 300 -X -k "$S34_REC/record"
    s34_rc=$?
    unset TMR_TEST_WORKER_HOLD
    [ $s34_rc -eq 0 ] || finish S34
    bounded 900 ./counter_client -u 0:20 $SERVICE 400 >s34.client.4.log 2>&1
    client_counts s34.client.4.log
    check "the proxy is still running after intake was closed beyond the limit" running "$PROXY"
    if grep -q 'fatal' "$PLOG"; then
        bad "the proxy's log has a fatal line: $(grep fatal "$PLOG" | head -1)"
    else
        ok "no fatal line in the proxy's log"
    fi
    check "the client: every one of its 400 requests answered right ($(grep '^counter_client: requests=' s34.client.4.log | tail -1))" \
        grep -q '^counter_client: requests=400 correct=400 wrong=0 errors=0$' s34.client.4.log
    wait_until 100 dstat_is mode TRIPLEX || bad "the group is not TRIPLEX (mode=$(dstat mode))"
    expect_dstat mode TRIPLEX
    stop_proxy
    rm -rf "$S34_REC"
    kill_leftovers
fi

finish S34
