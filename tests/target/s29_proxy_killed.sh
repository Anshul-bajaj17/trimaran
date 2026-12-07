#!/bin/sh
# S29: the proxy is a single point of failure, and this is what a client sees of it. When the proxy is
# killed, the client of each demo must fall back at its next request: the lander flies by its
# backup law to the ground, the pump stops with its alarm and stays stopped. Neither takes the missing
# answer for an answer, and neither waits for ever. PLAN.md 6.15 (decision 45), section 11.
#
#   part 1  the lander: lander_sim flies on guidance.tmr; after 150 requests the proxy is killed with
#           SIGKILL. The lander says once that guidance does not answer and why, flies by the backup law
#           from that tick to the ground, never returns to guidance, counts every later tick as refused and
#           no answer as wrong, and comes down: a hard landing, which is what the backup law gives, not a
#           crash
#   part 2  the pump: pump_sim infuses on dose.tmr; after 150 requests the proxy is killed. The pump raises
#           its alarm at the next tick, stops, stays stopped and ends: less than the prescription is
#           delivered and nothing after the alarm
#
#   part 3  the lander again, with two faults at once: one replica is frozen (SIGSTOP), and while the proxy
#   part 4  waits for its answer the proxy is killed.
#           (the pump)  The client must not wait for ever: it falls back by its own time
#           limit, the lander to the backup law, the pump to its alarm. The proxy is started with a
#           request deadline of 5 s for these parts, so that it does not take the frozen replica out first
#
# In parts 1 and 2: nothing is to serve afterwards (no service name, no status file, no new proxy), and the
# proxy leaves its three replicas, as section 11 says; the test stops them.
# S29_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

KILL_AFTER=150

only() {
    [ -z "${S29_ONLY:-}" ] && return 0
    case ",$S29_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

voted_enough() {
    [ "$(dstat voted)" -ge $KILL_AFTER ] 2>/dev/null
}

# value <log> <key>: a value from the client's last line
value() {
    grep ' outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# kill_proxy_under <client pid> <client log> <what>: waits for the requests, kills the proxy, waits for the
# client to end by itself. Sets VOTED to the requests decided when the proxy was killed.
kill_proxy_under() {
    if ! wait_until 300 voted_enough; then
        bad "$3: the group did not decide $KILL_AFTER requests (voted=$(dstat voted))"
        kill -KILL "$1" 2>/dev/null
        return 1
    fi
    VOTED=$(dstat voted)
    kill -KILL "$PROXY"
    wait "$PROXY" 2>/dev/null
    echo "-- the proxy (pid $PROXY) was killed with SIGKILL after $VOTED decided requests --"
    kp_i=0
    while running "$1" && [ $kp_i -lt 600 ]; do
        sleep 0.1
        kp_i=$((kp_i + 1))
    done
    if running "$1"; then
        bad "$3: the client is still running 60 s after the proxy was killed"
        kill -KILL "$1" 2>/dev/null
        wait "$1" 2>/dev/null
        sed 's/^/  | /' "$2"
        return 1
    fi
    wait "$1"
    check "$3: the client ended by itself with status 0 (it was $?)" [ $? -eq 0 ]
    sed 's/^/  | /' "$2" | cut -c1-330
    return 0
}

# after_the_kill <program of the replicas>
after_the_kill() {
    check "after the kill: no service name $SERVICE" [ ! -e /dev/name/local/$SERVICE ]
    check "after the kill: no status file" [ ! -e "$STATUS" ]
    check "no proxy is running" sh -c "! pidin -P tmr_proxy -F %a 2>/dev/null | grep -q '[0-9]'"
    ak_n=$(pidin -P "$1" -F %a 2>/dev/null | grep -c '[0-9]')
    check "after the kill: $ak_n processes of $1 (section 11: the proxy leaves its replicas)" [ "$ak_n" -eq 3 ]
    kill_leftovers
}

if only 1; then
    echo "== S29 part 1: the proxy is killed under the lander =="
    kill_leftovers
    start_guidance s29.proxy.1.log || finish S29
    L=s29.lander.log
    ./lander_sim -p 20 $SERVICE >$L 2>&1 &
    CLIENT=$!
    if kill_proxy_under $CLIENT $L "the lander"; then
        N=$(grep -c 'no answer from guidance (.*); flying by the backup law' $L)
        check "the lander says once that guidance does not answer, and flies by the backup law ($N lines)" [ "$N" -eq 1 ]
        WHY=$(sed -n 's/.* no answer from guidance (\(.*\)); flying by the backup law.*/\1/p' $L | head -1)
        check "the error it was given is one our client takes for a lost connection" \
            sh -c "[ '$WHY' = 'Bad file descriptor' ] || [ '$WHY' = 'No such process' ]"
        FROM=$(value $L backup_from)
        TICKS=$(value $L ticks)
        check "it fell back at the first tick after the kill, or the one after (backup_from=$FROM, $VOTED requests were decided)" \
            [ "${FROM:-0}" -gt "$VOTED" -a "${FROM:-0}" -le $((VOTED + 2)) ]
        check "it never returned to guidance (returns=$(value $L returns) law=$(value $L law))" \
            [ "$(value $L returns)" = 0 -a "$(value $L law)" = backup ]
        check "every tick from there to the ground was without an answer (refused=$(value $L refused), ticks=$TICKS)" \
            [ "$(value $L refused)" -eq $((TICKS - FROM + 1)) ]
        check "no missing answer was taken for an answer (wrong=$(value $L wrong))" [ "$(value $L wrong)" = 0 ]
        check "the lander came down by the backup law: a hard landing, not a crash (outcome=$(value $L outcome) landing=$(value $L landing))" \
            [ "$(value $L outcome)" = LANDED -a "$(value $L landing)" = HARD_LANDING ]
        after_the_kill guidance_svc
    fi
    kill_leftovers
fi

# frozen_case <client pid> <client log> <what>: after the requests, freezes the replica of slot 0, kills the
# proxy while it waits for that replica, and waits for the client to end by itself
frozen_case() {
    if ! wait_until 300 voted_enough; then
        bad "$3: the group did not decide $KILL_AFTER requests (voted=$(dstat voted))"
        kill -KILL "$1" 2>/dev/null
        return 1
    fi
    FROZEN=$(dstat replica.0.pid)
    kill -STOP "$FROZEN"
    sleep 0.3
    VOTED=$(dstat voted)
    # Two replicas still answer, so requests go on being decided until four are open for the frozen one
    # (the window of 2.3). Then the proxy takes no further request, and waits for the frozen replica.
    sleep 0.3
    check "$3: the group has stopped deciding requests and waits for the frozen replica, which it has not taken out (voted=$VOTED, then $(dstat voted); replica.0.state=$(dstat replica.0.state))" \
        [ "$(dstat voted)" = "$VOTED" -a "$(dstat replica.0.state)" = HEALTHY ]
    kill -KILL "$PROXY"
    echo "-- the replica of slot 0 (pid $FROZEN) was frozen, and the proxy (pid $PROXY) killed while it waited for it, after $VOTED decided requests --"
    sleep 1
    check "$3: one second after the kill the service's name is still there (the case this part is for)" \
        [ -e /dev/name/local/$SERVICE ]
    fc_i=0
    while running "$1" && [ $fc_i -lt 600 ]; do
        sleep 0.1
        fc_i=$((fc_i + 1))
    done
    if running "$1"; then
        bad "$3: the client is still running 60 s after the proxy was killed: it waits for an answer that cannot come"
        kill -KILL "$1" 2>/dev/null
        wait "$1" 2>/dev/null
        sed 's/^/  | /' "$2"
        kill -CONT "$FROZEN" 2>/dev/null
        return 1
    fi
    wait "$1"
    check "$3: the client ended by itself with status 0 (it was $?)" [ $? -eq 0 ]
    sed 's/^/  | /' "$2" | cut -c1-330
    return 0
}

# thaw: sends SIGCONT to the frozen replica, and waits until the service's name is gone
thaw() {
    kill -CONT "$FROZEN" 2>/dev/null
    wait_until 50 test ! -e /dev/name/local/$SERVICE
    check "after SIGCONT to the frozen replica, the service's name is gone" [ ! -e /dev/name/local/$SERVICE ]
    kill_leftovers
}

if only 2; then
    echo "== S29 part 2: the proxy is killed under the pump =="
    kill_leftovers
    SERVICE=dose.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s29.proxy.2.log
    ./tmr_proxy $SERVICE ./dose_svc >"$PLOG" 2>&1 &
    PROXY=$!
    wait_until 100 test -e /dev/name/local/$SERVICE || { bad "tmr_proxy did not attach the name $SERVICE"; cat "$PLOG"; finish S29; }
    L=s29.pump.log
    ./pump_sim -p 20 $SERVICE >$L 2>&1 &
    CLIENT=$!
    if kill_proxy_under $CLIENT $L "the pump"; then
        N=$(grep -c 'ALARM: no answer from the dose service (.*); the pump is stopped and stays stopped' $L)
        check "the pump raises its alarm once and says that it is stopped ($N lines)" [ "$N" -eq 1 ]
        WHY=$(sed -n 's/.* ALARM: no answer from the dose service (\(.*\)); the pump is stopped.*/\1/p' $L | head -1)
        check "the error it was given is one our client takes for a lost connection" \
            sh -c "[ '$WHY' = 'Bad file descriptor' ] || [ '$WHY' = 'No such process' ]"
        AT=$(value $L alarm_tick)
        check "the alarm came at the first tick after the kill, or the one after (alarm_tick=$AT, $VOTED requests were decided)" \
            [ "${AT:-0}" -gt "$VOTED" -a "${AT:-0}" -le $((VOTED + 2)) ]
        check "the pump ended stopped with its alarm (outcome=$(value $L outcome) finished=$(value $L finished))" \
            [ "$(value $L outcome)" = STOPPED_WITH_ALARM -a "$(value $L finished)" = 0 ]
        check "nothing was delivered after the alarm: the last tick with a delivery is the one before it (ticks=$(value $L ticks))" \
            [ "$(value $L ticks)" -eq $((AT - 1)) ]
        check "less than the prescription was delivered, and not nothing ($(value $L delivered_ul) of $(value $L prescribed_ul) uL)" \
            [ "$(value $L delivered_ul)" -gt 0 -a "$(value $L delivered_ul)" -lt "$(value $L prescribed_ul)" ]
        check "no missing answer was taken for an answer (wrong=$(value $L wrong))" [ "$(value $L wrong)" = 0 ]
        after_the_kill dose_svc
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
fi

if only 3; then
    echo "== S29 part 3: the proxy is killed under the lander while a replica is frozen =="
    kill_leftovers
    start_guidance s29.proxy.3.log -d 5000 || finish S29
    L=s29.lander.3.log
    ./lander_sim -p 20 $SERVICE >$L 2>&1 &
    CLIENT=$!
    if frozen_case $CLIENT $L "the lander"; then
        WHY=$(sed -n 's/.* no answer from guidance (\(.*\)); flying by the backup law.*/\1/p' $L | head -1)
        check "the lander stopped waiting by its own time limit ('$WHY')" \
            sh -c "echo '$WHY' | grep -q '^no answer within [0-9]* ms\$'"
        FROM=$(value $L backup_from)
        check "it fell back at the request that was never answered (backup_from=$FROM, $VOTED requests were decided)" \
            [ "${FROM:-0}" -eq $((VOTED + 1)) ]
        check "it never returned to guidance (returns=$(value $L returns) law=$(value $L law))" \
            [ "$(value $L returns)" = 0 -a "$(value $L law)" = backup ]
        check "no missing answer was taken for an answer (wrong=$(value $L wrong))" [ "$(value $L wrong)" = 0 ]
        check "the lander came down by the backup law: a hard landing, not a crash (outcome=$(value $L outcome) landing=$(value $L landing))" \
            [ "$(value $L outcome)" = LANDED -a "$(value $L landing)" = HARD_LANDING ]
        thaw
    fi
    kill_leftovers
fi

if only 4; then
    echo "== S29 part 4: the proxy is killed under the pump while a replica is frozen =="
    kill_leftovers
    SERVICE=dose.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s29.proxy.4.log
    ./tmr_proxy -d 5000 $SERVICE ./dose_svc >"$PLOG" 2>&1 &
    PROXY=$!
    wait_until 100 test -e /dev/name/local/$SERVICE || { bad "tmr_proxy did not attach the name $SERVICE"; cat "$PLOG"; finish S29; }
    L=s29.pump.4.log
    ./pump_sim -p 20 $SERVICE >$L 2>&1 &
    CLIENT=$!
    if frozen_case $CLIENT $L "the pump"; then
        WHY=$(sed -n 's/.* ALARM: no answer from the dose service (\(.*\)); the pump is stopped.*/\1/p' $L | head -1)
        check "the pump stopped waiting by its own time limit ('$WHY')" \
            sh -c "echo '$WHY' | grep -q '^no answer within [0-9]* ms\$'"
        AT=$(value $L alarm_tick)
        check "the alarm is for the request that was never answered (alarm_tick=$AT, $VOTED requests were decided)" \
            [ "${AT:-0}" -eq $((VOTED + 1)) ]
        check "the pump ended stopped with its alarm (outcome=$(value $L outcome) finished=$(value $L finished))" \
            [ "$(value $L outcome)" = STOPPED_WITH_ALARM -a "$(value $L finished)" = 0 ]
        check "less than the prescription was delivered, and not nothing ($(value $L delivered_ul) of $(value $L prescribed_ul) uL)" \
            [ "$(value $L delivered_ul)" -gt 0 -a "$(value $L delivered_ul)" -lt "$(value $L prescribed_ul)" ]
        check "no missing answer was taken for an answer (wrong=$(value $L wrong))" [ "$(value $L wrong)" = 0 ]
        thaw
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
fi

finish S29
