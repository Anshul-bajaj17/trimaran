#!/bin/sh
# S32: what tmr_proxy -k <record> asks for before it starts, who may read a replica's state when it is on,
# who may touch the record, and the case it does not cover (PLAN.md 13.13).
#
#   part 1  the option refuses to start, and says why: without -r resync; started as a user that is not
#           root; a record that is not root's, or that others may write, or in a directory that is not
#           root's; a record that cannot be read. Nothing is started and nothing is left.
#           On a target without a security policy: it refuses, and says that it needs the policy; that is
#           all this test can check there
#   part 2  who may read a replica's state. With -k a replica answers DIGEST and GET_STATE to a process
#           with the proxy's type that is not its parent, because the proxy after a restart is such a
#           process. It answers nothing else to it: not SET_STATE, not PING, not a request. It answers
#           nothing at all to root without a type, and a process with the replicas' type or without one must
#           not connect (our policy gives it no right to), as before. Without -k nothing has changed: the read is refused too
#   part 3  the record: the replicas' user and a process with the replicas' type cannot read it, write it
#           or remove it, and a replica of the group cannot either
#   part 4  not covered: the proxy dies while a replica is hung. That is two faults. A proxy started
#   part 5  beside it ends with status 3; the client
#   (pump)  must fall back by its own time limit, the lander to
#           its backup law, the pump to its alarm. No wrong answer, ever. When the hung replica runs again
#           the next start takes the state over, and the group is whole; the client has fallen back for good
#   part 6  what the pump does when its service's proxy is started again (pump_sim -K): the proxy is killed
#           with no replica hung and started again. The pump raises its alarm at the request that got no
#           answer, stops, looks for the service again, says that it is there, sends nothing and stays
#           stopped; the group has taken the state over meanwhile
#
# S32_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

SVC_UID=990
PROXY_TYPE=tmr_proxy_t
REPLICA_TYPE=tmr_replica_t

only() {
    [ -z "${S32_ONLY:-}" ] && return 0
    case ",$S32_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

# refuses <description> <status> <text the output must have> <command...>: the command ends by itself with
# that status and that text, and leaves no name and no replica
refuses() {
    rf_desc=$1
    rf_rc=$2
    rf_text=$3
    shift 3
    bounded 100 "$@" >s32.refuse.log 2>&1
    rf_got=$?
    sed 's/^/  | /' s32.refuse.log | cut -c1-300
    check "$rf_desc: it ends with status $rf_rc (it was $rf_got)" [ "$rf_got" -eq "$rf_rc" ]
    check "$rf_desc: it says why" grep -q -- "$rf_text" s32.refuse.log
    svc_look
    check "$rf_desc: no name and no replica are left" [ ! -e /dev/name/local/$SERVICE -a ! -e "$LOCKNAME.$SERVICE" -a "$SVC_N" -eq 0 ]
    kill_leftovers
}

if ! policy_in_force; then
    echo "== S32: no security policy is in force on this target =="
    echo "   $(./policy_probe id 2>&1)"
    [ -n "${S32_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    forget_group
    refuses "tmr_proxy -k without a security policy" 1 "fatal: -k needs the security policy" ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc
    check "no record was made" [ ! -e "$KEEP" ]
    start_proxy s32.proxy.0.log || finish S32
    ./counter_client $SERVICE 100 >s32.client.0.log 2>&1
    check "without -k the proxy serves as before: 100 requests, every answer right" grep -q ' correct=100 wrong=0 errors=0$' s32.client.0.log
    stop_proxy
    finish S32
fi

if only 1; then
    echo "== S32 part 1: what the option refuses =="
    forget_group
    refuses "-k with -r stateless" 2 "-k needs -r resync" ./tmr_proxy -k "$KEEP" -r stateless $SERVICE ./counter_svc
    refuses "-k with -r off" 2 "-k needs -r resync" ./tmr_proxy -k "$KEEP" -r off $SERVICE ./counter_svc
    check "no record was made" [ ! -e "$KEEP" ]
    refuses "-k started as a user that is not root" 1 "fatal: -k needs a start as root" \
        on -u $SVC_UID -T $PROXY_TYPE ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc
    check "no record was made" [ ! -e "$KEEP" ]
    : >"$KEEP"
    chown $SVC_UID "$KEEP"
    refuses "a record that belongs to the replicas' user" 1 "fatal: -k $KEEP: the record must be root's" ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc
    rm -f "$KEEP"
    : >"$KEEP"
    chmod 666 "$KEEP"
    refuses "a record that others may write" 1 "fatal: -k $KEEP: the record must be root's" ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc
    rm -f "$KEEP"
    mkdir -p s32.dir
    chmod 777 s32.dir
    refuses "a record in a directory that others may write" 1 "fatal: -k $PWD/s32.dir/keep.record: the directory of the record must be root's" \
        ./tmr_proxy -k "$PWD/s32.dir/keep.record" $SERVICE ./counter_svc
    check "no record was made there" [ ! -e s32.dir/keep.record ]
    # The same directory, named by a path of more than 511 bytes (review, F11): the directory that is
    # checked must be the one the record is in, not the one a path cut short would name.
    LONG=$PWD
    I=0
    while [ $I -lt 260 ]; do
        LONG=$LONG/.
        I=$((I + 1))
    done
    LONG=$LONG/s32.dir/keep.record
    bounded 100 ./tmr_proxy -k "$LONG" $SERVICE ./counter_svc >s32.refuse.log 2>&1
    RC=$?
    sed 's/^/  | /' s32.refuse.log | cut -c1-200
    check "a record in that directory, named by a path of ${#LONG} bytes: it ends with status 1 (it was $RC)" [ "$RC" -eq 1 ]
    check "a path of ${#LONG} bytes: no record was made in the directory that others may write" [ ! -e s32.dir/keep.record ]
    svc_look
    check "a path of ${#LONG} bytes: no name and no replica are left" [ ! -e /dev/name/local/$SERVICE -a "$SVC_N" -eq 0 ]
    kill_leftovers
    rm -rf s32.dir
    echo "this is not a record" >"$KEEP"
    chmod 600 "$KEEP"
    refuses "a record that cannot be read" 1 "fatal: -k $KEEP: the record holds no copy that is whole" ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc
    check "the file was left as it was" grep -q '^this is not a record$' "$KEEP"
    rm -f "$KEEP"
    # The proxy's test hook is not taken from the environment alone (review, F11): a proxy with -k that is
    # started where TMR_TEST_TAKEOVER_DIE is set, as a shell that ran a test might leave it, forms its
    # group and serves.
    TMR_TEST_TAKEOVER_DIE=request:3:012
    export TMR_TEST_TAKEOVER_DIE
    start_keep s32.proxy.1h.log
    RC=$?
    unset TMR_TEST_TAKEOVER_DIE
    if [ $RC -eq 0 ]; then
        ./counter_client $SERVICE 20 >s32.client.1h.log 2>&1
        check "TMR_TEST_TAKEOVER_DIE inherited, and the tests' option not given: 20 requests, every answer right" \
            grep -q ' correct=20 wrong=0 errors=0$' s32.client.1h.log
        check "the proxy is still running" [ -e "/proc/$PROXY" ]
        check "its log has no line of the test hook" sh -c "! grep -q 'keep: test: ' s32.proxy.1h.log"
        check "without -X the status device has no line test_hooks" sh -c "! grep -q '^test_hooks=' $STATUS"
        stop_proxy
    fi
    forget_group
    # With -X the proxy says so, where an operator looks (decision 52): in its log, which is also slog2's,
    # and on the status device. With -k and without. The log's line is the whole warning, which names
    # every variable that -X arms (decision 56): src/proxy/main.c.
    X_WARNING='tmr_proxy: test: -X was given: the hooks of the tests are armed (TMR_TEST_WORKER_HOLD is acted on, and with -k also TMR_TEST_TAKEOVER_DIE, TMR_TEST_KEEP_WAIT_MS and TMR_TEST_KEEP_PUT_MS). Not for a proxy that is in service'
    for XK in "-k $KEEP" ""; do
        XL="without -k"
        [ -n "$XK" ] && XL="with -k"
        start_proxy s32.proxy.1x.log -X $XK
        RC=$?
        if [ $RC -eq 0 ]; then
            check "-X $XL: the log says that the tests' hooks are armed, and names every variable they act on" \
                grep -qxF "$X_WARNING" s32.proxy.1x.log
            check "-X $XL: the status device says test_hooks=1 ($(dstat test_hooks))" [ "$(dstat test_hooks)" = 1 ]
            XS=$(slog2info -b tmr_proxy 2>&1 | grep " tmr_proxy\.$PROXY " | grep -c 'test: -X was given')
            check "-X $XL: slog2info shows the line for this proxy (pid $PROXY; lines: $XS)" [ "$XS" -ge 1 ]
            ./counter_client $SERVICE 5 >s32.client.1x.log 2>&1
            check "-X and no variable: 5 requests, every answer right" grep -q ' correct=5 wrong=0 errors=0$' s32.client.1x.log
            stop_proxy
        fi
        forget_group
    done
    # The record of another group (review, finding 4): a group "counter" serves and its proxy is killed;
    # a proxy for "counter2" is given the same file. It must end, and must not write to it.
    if start_keep s32.proxy.1.log; then
        ./counter_client $SERVICE 20 >s32.client.1.log 2>&1
        note_replicas
        kill_proxy
        SUM=$(cksum <"$KEEP")
        bounded 100 ./tmr_proxy -k "$KEEP" counter2 ./counter_svc >s32.refuse.log 2>&1
        RC=$?
        sed 's/^/  | /' s32.refuse.log | cut -c1-300
        check "the record of another service: it ends with status 1 (it was $RC)" [ "$RC" -eq 1 ]
        check "the record of another service: it says why" \
            grep -q -- "fatal: -k $KEEP: the record is that of the service counter, not of counter2" s32.refuse.log
        check "the record of another service: no name was attached for counter2, and no lock taken" \
            [ ! -e /dev/name/local/counter2 -a ! -e "$LOCKNAME.counter2" ]
        check "the record was not written to (cksum $(cksum <"$KEEP"), was $SUM)" [ "$(cksum <"$KEEP")" = "$SUM" ]
        expect_record phase SERVING
        check "the three replicas of the group the record is of were not touched" \
            [ -e "/proc/$OLD0" -a -e "/proc/$OLD1" -a -e "/proc/$OLD2" ]
        expect_svc_count 3 "three counter_svc processes: nothing was started for counter2"
        if start_keep s32.proxy.1b.log; then
            check "the proxy of the service the record is of takes its group over after that" \
                grep -q '^tmr_proxy: takeover completed: mode=TRIPLEX ' s32.proxy.1b.log
            stop_proxy
        fi
    fi
    kill_leftovers
    rm -f "$KEEP"
fi

# ctl <expected line> <description> <on's options, or ""> <ctl_client arguments...>
ctl() {
    ct_want=$1
    ct_desc=$2
    ct_on=$3
    shift 3
    if [ -n "$ct_on" ]; then
        ct_got=$(bounded 100 on $ct_on ./ctl_client "$@" 2>&1 | head -1)
    else
        ct_got=$(bounded 100 ./ctl_client "$@" 2>&1 | head -1)
    fi
    if echo "$ct_got" | grep -E -q "^ctl_client: $ct_want\$"; then
        ok "$ct_desc: $ct_got"
    else
        bad "$ct_desc: '$ct_got', expected 'ctl_client: $ct_want'"
    fi
}

if only 2; then
    echo "== S32 part 2: who may read a replica's state, with -k =="
    forget_group
    if start_keep s32.proxy.2a.log; then
        ./counter_client $SERVICE 20 >s32.client.2.log 2>&1
        RNAME=$SERVICE.r0.g1
        AS_PROXY="-u $SVC_UID -T $PROXY_TYPE"
        ctl 'digest: status=0 digest=[0-9a-f]{16}' "the proxy's type, not the parent: DIGEST is answered" "$AS_PROXY" $RNAME digest
        ctl 'get: status=8 bytes=[0-9a-f]{16} digest=[0-9a-f]{16}' "the proxy's type, not the parent: GET_STATE is answered" "$AS_PROXY" $RNAME get
        ctl 'set: error=EPERM' "the proxy's type, not the parent: SET_STATE is refused" "$AS_PROXY" $RNAME set $(le64 12345)
        ctl 'ping: error=EPERM' "the proxy's type, not the parent: PING is refused" "$AS_PROXY" $RNAME ping
        OUT=$(bounded 100 on $AS_PROXY ./counter_client -a 1 $RNAME 2>&1 | head -1)
        check "the proxy's type, not the parent: a request is refused ($OUT)" sh -c "echo '$OUT' | grep -q 'failed: Operation not permitted'"
        ctl 'digest: error=EPERM' "root without a type: DIGEST is refused" "" $RNAME digest
        ctl 'get: error=EPERM' "root without a type: GET_STATE is refused" "" $RNAME get
        OUT=$(bounded 100 on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe nopen $RNAME 2>&1 | head -1)
        check "the replicas' own type: not connected, as our policy asks ($OUT)" [ "$OUT" = "policy_probe: $RNAME: refused at the connection: Operation not permitted" ]
        OUT=$(bounded 100 on -u $SVC_UID ./policy_probe nopen $RNAME 2>&1 | head -1)
        check "the replicas' user without a type: not connected, as our policy asks ($OUT)" [ "$OUT" = "policy_probe: $RNAME: refused at the connection: Operation not permitted" ]
        expect_totals "$(./counter_client -g $SERVICE | sed -n 's/^total=//p')"
        expect_dstat faults_detected 0
        stop_proxy
    fi
    kill_leftovers
    echo "== S32 part 2: the same read without -k: refused, as before =="
    if start_proxy s32.proxy.2b.log; then
        RNAME=$SERVICE.r0.g1
        ctl 'digest: error=EPERM' "the proxy's type, not the parent, no -k: DIGEST is refused" "-u $SVC_UID -T $PROXY_TYPE" $RNAME digest
        ctl 'get: error=EPERM' "the proxy's type, not the parent, no -k: GET_STATE is refused" "-u $SVC_UID -T $PROXY_TYPE" $RNAME get
        check "without -k the status device has no key of the option" sh -c "! grep -E -q '^keep_|^takeovers=' $STATUS"
        check "without -k the proxy holds no second name" [ ! -e "$LOCKNAME.$SERVICE" ]
        stop_proxy
    fi
    kill_leftovers
    echo "== S32 part 2: without -k, whatever the environment the proxy was started in says =="
    # The rule follows the proxy's own -k and nothing it inherited (review, finding 5): a proxy without -k
    # that is started with TMR_KEEP=1 in its environment, as a shell that ran a -k test might leave it.
    TMR_KEEP=1
    export TMR_KEEP
    start_proxy s32.proxy.2c.log
    RC=$?
    unset TMR_KEEP
    if [ $RC -eq 0 ]; then
        RNAME=$SERVICE.r0.g1
        ./counter_client $SERVICE 5 >s32.client.2c.log 2>&1
        ctl 'digest: error=EPERM' "no -k, TMR_KEEP=1 inherited: DIGEST from the proxy's type, not the parent, is refused" "-u $SVC_UID -T $PROXY_TYPE" $RNAME digest
        ctl 'get: error=EPERM' "no -k, TMR_KEEP=1 inherited: GET_STATE is refused" "-u $SVC_UID -T $PROXY_TYPE" $RNAME get
        # The message with which a proxy with -k opens the read counts from the parent only.
        ctl 'raw: error=EPERM' "the message KEEP from the proxy's type, not the parent, is refused" "-u $SVC_UID -T $PROXY_TYPE" $RNAME raw 5 0 0
        ctl 'digest: error=EPERM' "and DIGEST is refused after it as before" "-u $SVC_UID -T $PROXY_TYPE" $RNAME digest
        stop_proxy
    fi
    kill_leftovers
fi

if only 3; then
    echo "== S32 part 3: who may touch the record =="
    forget_group
    if start_keep s32.proxy.3.log; then
        ./counter_client $SERVICE 20 >s32.client.3.log 2>&1
        SEQ=$(record_value seq)
        check "the record is a file of root's that nobody else may read or write ($(ls -ln "$KEEP" | cut -c1-40))" \
            sh -c "ls -ln '$KEEP' | grep -q '^-rw------- *[0-9]* *0 '"
        check "its directory is root's and others may not write it ($(ls -lnd "$(dirname "$KEEP")" | cut -c1-40))" \
            sh -c "ls -lnd '$(dirname "$KEEP")' | grep -q '^d....-..-. *[0-9]* *0 '"
        for WHO in "-u $SVC_UID" "-u $SVC_UID -T $REPLICA_TYPE" "-u $SVC_UID -T $PROXY_TYPE"; do
            check "on $WHO: a file that is open to all can be read, so the next checks mean something" sh -c "on $WHO cat ./limit.sh"
            check "on $WHO: the record cannot be read" sh -c "! on $WHO cat '$KEEP'"
            check "on $WHO: the record cannot be written" sh -c "! on $WHO sh -c 'echo x >>$KEEP'"
            check "on $WHO: the record cannot be removed" sh -c "! on $WHO rm -f '$KEEP' || test -e '$KEEP'"
            check "on $WHO: the record cannot be replaced" sh -c "! on $WHO mv '$KEEP' '$KEEP.gone' || test -e '$KEEP'"
        done
        check "the record is as it was (seq $(record_value seq), was $SEQ)" [ "$(record_value seq)" = "$SEQ" -a -n "$SEQ" ]
        expect_record phase SERVING
        note_replicas
        T=$(./counter_client -g $SERVICE | sed -n 's/^total=//p')
        kill_proxy
        if start_keep s32.proxy.3b.log; then
            expect_taken_over 0,1,2 3 "$T"
        fi
    fi
    kill_leftovers
fi

# value <log> <key>: a value from the client's last line
value() {
    grep ' outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

voted_enough() {
    [ "$(dstat voted)" -ge 150 ] 2>/dev/null
}

# hung_case <what> <replica program> <client pid> <client log>: after 150 requests the replica of slot 0 is
# frozen and the proxy is killed while it waits for it. A second proxy is started at once, as a launcher
# would. The client must end by itself. Then the replica is let go and the proxy started once more.
hung_case() {
    if ! wait_until 300 voted_enough; then
        bad "$1: the group did not decide 150 requests (voted=$(dstat voted))"
        kill -KILL "$3" 2>/dev/null
        return 1
    fi
    note_replicas
    kill -STOP "$OLD0"
    sleep 0.5
    VOTED=$(dstat voted)
    kill -KILL "$PROXY"
    echo "-- the replica of slot 0 (pid $OLD0) was frozen, and the proxy (pid $PROXY) killed while it waited for it, after $VOTED decided requests --"
    sleep 1
    check "$1: one second after the kill the service's name and the proxy's own are still there (the case this part is for)" \
        [ -e /dev/name/local/$SERVICE -a -e "$LOCKNAME.$SERVICE" ]
    bounded 100 ./tmr_proxy -k "$KEEP" -d 5000 $SERVICE "$2" >s32.second.log 2>&1
    hc_rc=$?
    check "$1: a proxy started now ends with status 3 and changes nothing (it was $hc_rc: $(head -1 s32.second.log))" \
        [ $hc_rc -eq 3 ]
    hc_i=0
    while running "$3" && [ $hc_i -lt 600 ]; do
        sleep 0.1
        hc_i=$((hc_i + 1))
    done
    if running "$3"; then
        bad "$1: the client is still running 60 s after the proxy was killed: it waits for an answer that cannot come"
        kill -KILL "$3" 2>/dev/null
        wait "$3" 2>/dev/null
        kill -CONT "$OLD0" 2>/dev/null
        return 1
    fi
    wait "$3"
    check "$1: the client ended by itself with status 0 (it was $?)" [ $? -eq 0 ]
    sed 's/^/  | /' "$4" | cut -c1-330
    check "$1: no missing answer was taken for an answer, and no answer was wrong (wrong=$(value "$4" wrong))" [ "$(value "$4" wrong)" = 0 ]
    kill -CONT "$OLD0" 2>/dev/null
    wait "$PROXY" 2>/dev/null
    wait_until 100 proxy_gone || bad "$1: 10 s after SIGCONT to the frozen replica, the killed proxy's names are still there"
    PLOG=s32.third.log
    ./tmr_proxy -k "$KEEP" -d 5000 $SERVICE "$2" >"$PLOG" 2>&1 &
    PROXY=$!
    if wait_until 100 test -e /dev/name/local/$SERVICE; then
        grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
        expect_log "$1: a proxy started when the replica runs again takes the state over" \
            '^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=[012,]+ of survivors=[23]$'
        expect_dstat mode TRIPLEX
        check "$1: the old replicas are gone" [ ! -e "/proc/$OLD0" -a ! -e "/proc/$OLD1" -a ! -e "/proc/$OLD2" ]
    else
        bad "$1: the proxy started when the replica runs again did not attach the name"
        cat "$PLOG"
    fi
    return 0
}

if only 4; then
    echo "== S32 part 4: the proxy is killed under the lander while a replica is hung, with -k =="
    forget_group
    if start_guidance s32.proxy.4.log -k "$KEEP" -d 5000; then
        L=s32.lander.log
        ./lander_sim -p 20 $SERVICE >$L 2>&1 &
        if hung_case "the lander" ./guidance_svc $! $L; then
            WHY=$(sed -n 's/.* no answer from guidance (\(.*\)); flying by the backup law.*/\1/p' $L | head -1)
            check "the lander stopped waiting by its own time limit ('$WHY')" \
                sh -c "echo '$WHY' | grep -q '^no answer within [0-9]* ms\$'"
            check "it fell back at the request that was never answered (backup_from=$(value $L backup_from), $VOTED requests were decided)" \
                [ "$(value $L backup_from)" -eq $((VOTED + 1)) ]
            check "the lander came down by the backup law (outcome=$(value $L outcome) law=$(value $L law))" \
                [ "$(value $L outcome)" = LANDED -a "$(value $L law)" = backup ]
        fi
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
fi

if only 5; then
    echo "== S32 part 5: the proxy is killed under the pump while a replica is hung, with -k =="
    forget_group
    SERVICE=dose.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s32.proxy.5.log
    ./tmr_proxy -k "$KEEP" -d 5000 $SERVICE ./dose_svc >"$PLOG" 2>&1 &
    PROXY=$!
    if wait_until 100 test -e /dev/name/local/$SERVICE; then
        L=s32.pump.log
        ./pump_sim -p 20 $SERVICE >$L 2>&1 &
        if hung_case "the pump" ./dose_svc $! $L; then
            WHY=$(sed -n 's/.* ALARM: no answer from the dose service (\(.*\)); the pump is stopped.*/\1/p' $L | head -1)
            check "the pump stopped waiting by its own time limit ('$WHY')" \
                sh -c "echo '$WHY' | grep -q '^no answer within [0-9]* ms\$'"
            check "the alarm is for the request that was never answered (alarm_tick=$(value $L alarm_tick), $VOTED requests were decided)" \
                [ "$(value $L alarm_tick)" -eq $((VOTED + 1)) ]
            check "the pump ended stopped with its alarm (outcome=$(value $L outcome))" [ "$(value $L outcome)" = STOPPED_WITH_ALARM ]
        fi
    else
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
fi

if only 6; then
    echo "== S32 part 6: the proxy is killed under the pump and started again; the pump looks again and stays stopped =="
    forget_group
    SERVICE=dose.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s32.proxy.6a.log
    ./tmr_proxy -k "$KEEP" $SERVICE ./dose_svc >"$PLOG" 2>&1 &
    PROXY=$!
    if wait_until 100 test -e /dev/name/local/$SERVICE; then
        L=s32.pump.6.log
        ./pump_sim -K 8000 -p 20 $SERVICE >$L 2>&1 &
        C=$!
        wait_until 300 voted_enough || bad "the group did not decide 150 requests (voted=$(dstat voted))"
        note_replicas
        kill_proxy
        PLOG=s32.proxy.6b.log
        ./tmr_proxy -k "$KEEP" $SERVICE ./dose_svc >"$PLOG" 2>&1 &
        PROXY=$!
        wait_until 100 test -e /dev/name/local/$SERVICE || bad "the proxy that was started again did not attach the name"
        wait_client $C 300
        sed 's/^/  | /' $L | cut -c1-330
        grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
        check "the pump raised its alarm once, for the request the killed proxy did not answer" \
            [ "$(grep -E -c 'ALARM: no answer from the dose service \((Bad file descriptor|No such process)\); the pump is stopped and stays stopped' $L)" -eq 1 ]
        check "after the alarm it looked for the service again and found it" \
            grep -q '^pump_sim: dose.tmr after the alarm: the dose service has its name again\. The pump stays stopped and sends nothing' $L
        check "it stayed stopped (outcome=$(value $L outcome) finished=$(value $L finished))" \
            [ "$(value $L outcome)" = STOPPED_WITH_ALARM -a "$(value $L finished)" = 0 ]
        check "nothing was delivered after the alarm (ticks=$(value $L ticks), alarm_tick=$(value $L alarm_tick))" \
            [ "$(value $L ticks)" -eq $(($(value $L alarm_tick) - 1)) ]
        check "no answer was wrong (wrong=$(value $L wrong))" [ "$(value $L wrong)" = 0 ]
        expect_log "the group took the state over meanwhile" \
            '^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=[012,]+ of survivors=[23]$'
        expect_dstat mode TRIPLEX
        check "the request after the alarm was never sent: the new proxy has received nothing (received=$(dstat received))" \
            [ "$(dstat received)" = 0 ]
    else
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
fi

rm -f "$KEEP"
finish S32
