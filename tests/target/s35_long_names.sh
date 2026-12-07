#!/bin/sh
# S35: service names of up to 96 characters, with and without -k (decision 59; the audit of 27 November
# 2026, finding A3). Each replica's name is the service's with ".r<slot>.g<generation>" after it, so the
# names must have room for that suffix, and generation 2 must not be given the name of generation 1.
#
#   part 1  without -k, a name of 96 characters: the group forms; the three replicas are named exactly
#           <service>.r0.g1 to .r2.g1; a client is answered right; a replica that is killed comes back as
#           generation 2 under its own name, and the client is answered right again
#   part 2  without -k, a name of 97 characters: the proxy refuses it before it starts anything and says
#           that 96 is the most; no name is attached and no replica runs
#   part 3  with -k (where the security policy is in force), a name of 96 characters: the group forms with
#           the exact names, a killed replica comes back as generation 2, and a proxy started again after
#           the first was killed takes the state back from the replicas the first one left
#   part 4  with -k, a name of 97 characters is refused, also before anything is started
#
# S35_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

L96=$(printf 'long.%091d' 0 | tr 0 a)
L97=${L96}b

only() {
    [ -z "${S35_ONLY:-}" ] && return 0
    case ",$S35_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

use_service() {
    SERVICE=$1
    STATUS=/dev/tmr/$SERVICE/status
}

# expect_names <generation of slot 0> <of slot 1> <of slot 2>
expect_names() {
    en_i=0
    for en_g in "$@"; do
        en_want="$SERVICE.r$en_i.g$en_g"
        en_got=$(dstat replica.$en_i.name)
        if [ "$en_got" = "$en_want" ]; then
            ok "slot $en_i is named <service>.r$en_i.g$en_g (${#en_got} characters)"
        else
            bad "slot $en_i is named '$en_got', expected '$en_want'"
        fi
        check "the name of slot $en_i is attached" test -e "/dev/name/local/$en_want"
        en_i=$((en_i + 1))
    done
}

# restart_slot <slot>: kills the slot's replica and waits until the group is TRIPLEX again with one more resync
restart_slot() {
    rs_before=$(dstat resyncs_completed)
    rs_pid=$(dstat replica.$1.pid)
    kill -KILL "$rs_pid"
    wait_until 100 dstat_is replica.$1.gen 2 || bad "slot $1 was not started again as generation 2"
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not come back to TRIPLEX"
    wait_until 50 dstat_is resyncs_completed $((rs_before + 1)) || bad "no resync was completed for slot $1"
}

# refused <log> <tmr_proxy arguments...>: the proxy must end by itself, with a status that is not 0, having
# said why, and must have attached nothing and started nothing
refused() {
    rf_log=$1
    shift
    ./tmr_proxy "$@" >"$rf_log" 2>&1 &
    rf_p=$!
    rf_i=0
    while [ -e "/proc/$rf_p" ] && [ $rf_i -lt 50 ]; do sleep 0.1; rf_i=$((rf_i + 1)); done
    if [ -e "/proc/$rf_p" ]; then
        bad "a proxy for a name of ${#SERVICE} characters is still running after 5 s"
        kill -KILL "$rf_p" 2>/dev/null
    fi
    wait "$rf_p"
    rf_rc=$?
    sed 's/^/  | /' "$rf_log"
    check "the proxy ended with a status that is not 0 (it was $rf_rc)" [ "$rf_rc" -ne 0 ]
    check "it said that 96 characters is the most" grep -q 'at most 96 characters' "$rf_log"
    check "no service name was attached" [ ! -e "/dev/name/local/$SERVICE" ]
    check "no replica was started" [ "$(program_count counter_svc)" = 0 ]
}

if only 1; then
    echo "== S35 part 1: without -k, a service name of 96 characters =="
    kill_leftovers
    use_service "$L96"
    if start_proxy s35.proxy.1.log; then
        wait_until 50 dstat_is mode TRIPLEX || bad "the group is not TRIPLEX"
        expect_names 1 1 1
        ./counter_client $SERVICE 200 >s35.client.1a.log 2>&1
        expect_client s35.client.1a.log 200
        restart_slot 1
        expect_names 1 2 1
        ./counter_client $SERVICE 200 >s35.client.1b.log 2>&1
        expect_client s35.client.1b.log 200
        expect_dstat faults_detected 1
        stop_proxy
    fi
    kill_leftovers
fi

if only 2; then
    echo "== S35 part 2: without -k, a service name of 97 characters is refused =="
    kill_leftovers
    use_service "$L97"
    refused s35.proxy.2.log "$L97" ./counter_svc
    kill_leftovers
fi

if only 3 || only 4; then
    if ! policy_in_force; then
        echo "== S35 parts 3 and 4: no security policy is in force on this target, and -k does not start here =="
        [ -n "${S35_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    else
        if only 3; then
            echo "== S35 part 3: with -k, a service name of 96 characters, a restart and a take-over =="
            use_service "$L96"
            forget_group
            if start_keep s35.proxy.3a.log; then
                wait_until 50 dstat_is mode TRIPLEX || bad "the group is not TRIPLEX"
                expect_names 1 1 1
                restart_slot 0
                expect_names 2 1 1
                ./counter_client $SERVICE 300 >s35.client.3a.log 2>&1
                expect_client s35.client.3a.log 300
                T=$(./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p')
                kill_proxy
                if start_keep s35.proxy.3b.log; then
                    grep -E '^tmr_proxy: (keep|takeover)' s35.proxy.3b.log | sed 's/^/  | /'
                    wait_until 100 dstat_is mode TRIPLEX || bad "the group taken over is not TRIPLEX"
                    expect_dstat takeovers 1
                    check "the state was taken back: the total is $T, as before the proxy was killed" \
                        [ "$(./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p')" = "$T" ]
                    stop_proxy
                fi
            fi
            forget_group
        fi
        if only 4; then
            echo "== S35 part 4: with -k, a service name of 97 characters is refused =="
            use_service "$L97"
            forget_group
            refused s35.proxy.4.log -k "$KEEP" "$L97" ./counter_svc
            forget_group
        fi
    fi
fi
finish S35
