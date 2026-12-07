#!/bin/sh
# S31: what goes wrong around a take-over (tmr_proxy -k <record>; PLAN.md 13.13), and what must then hold.
# The test script is the launcher.
#
#   part 1  the new proxy dies too, at each step of the take-over: after it has read the survivors, after
#           its verdict, when the three new replicas are started, when they have been given the state, when
#           the record is committed, when the old ones are stopped. The old replicas stay until the commit;
#           the proxy after that one finishes the work: TRIPLEX with the right total, three replicas and
#           nothing left over from either attempt
#   part 2  a new replica fails while it is given the state (it refuses it; it keeps a wrong one): it is
#           replaced, as at any start, and the take-over completes
#   part 3  a latched SAFE_STOP survives the restart: by a kill, by an orderly stop, by a second kill. It
#           reads nothing and starts nothing. A reset ends it: the survivors are stopped and a new group is
#           formed, which is taken over as any other when its proxy is killed
#   part 4  a SAFE_STOP that a running group enters (no majority for a request) is written to the record
#           before the request is refused, and a proxy that is started after that one begins in SAFE_STOP
#   part 5  the limit of the restart loop: a proxy that is killed again and again without having answered
#           one request in between begins in SAFE_STOP at the start after the fifth; with a request
#           answered in between it never does
#   part 6  a second proxy that is started beside a running one ends with status 3 and changes nothing
#   part 7  a proxy that ends by a fatal error of its own leaves the latch, and the next begins in SAFE_STOP
#   part 9  a worker of a proxy that is going cannot reach the voter: nothing is written to the record and
#           no replica is stopped; the next proxy takes over
#   part 11 two workers held, by the test hook, between their note of an answer and their DONE pulse, past
#           the deadline: every answer the client is given is the replicas' answer to that request
#   part 10 the record's file is slow while a replica is repaired (every write 150 ms longer, the request
#           deadline 100 ms): replicas whose answers came in time are not taken out as late
#   part 8  a second proxy that had opened the record before the first one died acts on what the record
#           says once it holds the lock, not on what it said when the file was opened
# Added after the review: in part 1, an orderly stop in the middle of
# a take-over leaves the take-over to the next proxy; in part 2, the checks are made before any request,
# and two new replicas that keep the same wrong state are both replaced; in part 4, the proxy dies at the
# instant before its first refusal and the record must say SAFE_STOP then.
#
# S31_ONLY=<part>,... runs single parts.
TMR_TEST_LIMIT=900
cd "$(dirname "$0")" || exit 2
. ./lib.sh

only() {
    [ -z "${S31_ONLY:-}" ] && return 0
    case ",$S31_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

# On a target with no policy in force none of this can be checked: tmr_proxy -k does not start there, and
# S32 checks that it says so. The test says so and passes; with S31_NEED_POLICY=1 it fails there instead,
# which is what the mutation test asks for: a planted defect cannot be seen where the option cannot run.
if ! policy_in_force; then
    echo "== S31: no security policy is in force on this target: tmr_proxy -k does not start here (S32), and nothing of S31 can be checked =="
    echo "   $(./policy_probe id 2>&1)"
    [ -n "${S31_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    finish S31
fi

total_now() {
    ./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p'
}

show_takeover() {
    grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
}

group() {
    g_log=$1
    g_n=$2
    shift 2
    forget_group
    start_keep "$g_log" "$@" || return 1
    if [ "$g_n" -gt 0 ]; then
        ./counter_client $SERVICE "$g_n" >s31.client.tmp 2>&1 || bad "the first client failed: $(tail -2 s31.client.tmp | tr '\n' ' ')"
    fi
    T=$(total_now)
    note_replicas
    return 0
}

again() {
    start_keep "$@"
    ag_rc=$?
    show_takeover
    return $ag_rc
}

# dies_at <step> <log> [options...]: starts the proxy with its test hook and waits until it has died there
dies_at() {
    da_step=$1
    PLOG=$2
    shift 2
    TMR_TEST_TAKEOVER_DIE=$da_step ./tmr_proxy -X -k "$KEEP" "$@" $SERVICE ./counter_svc >"$PLOG" 2>&1 &
    PROXY=$!
    da_i=0
    while running "$PROXY" && [ $da_i -lt 150 ]; do
        sleep 0.1
        da_i=$((da_i + 1))
    done
    if running "$PROXY"; then
        bad "the proxy did not die at the step '$da_step' within 15 s"
        show_takeover
        kill -KILL "$PROXY"
    fi
    wait "$PROXY" 2>/dev/null
    show_takeover
    expect_log "the proxy died where the test asked" "^tmr_proxy: keep: test: dying at $da_step\$"
    wait_until 100 proxy_gone || bad "after the kill, proxy_gone does not hold"
}

# alive <pids...>: how many of them are running
alive() {
    al_n=0
    for al_p in "$@"; do
        [ "${al_p:-0}" -gt 0 ] && [ -e "/proc/$al_p" ] && al_n=$((al_n + 1))
    done
    echo $al_n
}

# reset_group: the operator's reset; waits for the new group
reset_group() {
    echo reset >/dev/tmr/$SERVICE/ctl
    wait_until 150 dstat_is mode TRIPLEX || bad "after the reset the group is not TRIPLEX (mode=$(dstat mode))"
}

if only 1; then
    for STEP in read verdict started installed committed stopped; do
        echo "== S31 part 1: the new proxy dies at the step '$STEP' =="
        group s31.proxy.1.$STEP.a.log 50 || continue
        kill_proxy
        dies_at $STEP s31.proxy.1.$STEP.b.log
        case $STEP in
        read | verdict)
            expect_record phase SERVING
            check "the three old replicas are running ($(alive $OLD0 $OLD1 $OLD2))" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
            ;;
        started | installed)
            expect_record phase TAKEOVER
            check "the three old replicas are running: they hold the only state that was checked ($(alive $OLD0 $OLD1 $OLD2))" \
                [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
            ;;
        committed)
            expect_record phase SERVING
            ;;
        stopped)
            expect_record phase SERVING
            check "the old replicas are gone ($(alive $OLD0 $OLD1 $OLD2) running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 0 ]
            ;;
        esac
        expect_record starts 1
        if again s31.proxy.1.$STEP.c.log; then
            expect_log "the proxy's verdict" '^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=0,1,2 of survivors=3$'
            expect_log "the take-over was completed" '^tmr_proxy: takeover completed: mode=TRIPLEX '
            expect_dstat mode TRIPLEX
            expect_dstat keep_phase SERVING
            expect_dstat keep_starts 2
            check "the old replicas are gone ($(alive $OLD0 $OLD1 $OLD2) running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 0 ]
            expect_svc_count 3 "three counter_svc processes are running: nothing is left of either attempt"
            svc_look
            check "they are the three of this proxy (running:$SVC_PIDS; the proxy's: $(dstat replica.0.pid) $(dstat replica.1.pid) $(dstat replica.2.pid))" \
                sh -c "for p in $SVC_PIDS; do case ' $(dstat replica.0.pid) $(dstat replica.1.pid) $(dstat replica.2.pid) ' in *\" \$p \"*) ;; *) exit 1 ;; esac; done"
            expect_totals "$T"
            ./counter_client -s $SERVICE 20 >s31.client.1.log 2>&1
            check "the group serves on: 20 requests, every answer right" grep -q ' correct=20 wrong=0 errors=0$' s31.client.1.log
            expect_dstat keep_starts 0
        fi
        kill_leftovers
    done
fi

if only 1; then
    echo "== S31 part 1: an orderly stop in the middle of a take-over =="
    # SIGTERM while a new replica is being given the state. The take-over is not finished and must not be
    # forgotten: the record still says TAKEOVER, the old replicas run, and the next proxy takes the state
    # over (review, finding 3 and r08).
    if group s31.proxy.1.term.a.log 50; then
        kill_proxy
        PLOG=s31.proxy.1.term.b.log
        ./tmr_proxy -k "$KEEP" -R 20000 $SERVICE ./counter_svc -f ".r1.g2:hangset:1" >"$PLOG" 2>&1 &
        PROXY=$!
        wait_until 100 grep -q '^counter_svc: counter.r1.g2 hanging inside SET_STATE$' "$PLOG" \
            || bad "the new replica of slot 1 did not hang in SET_STATE"
        expect_record phase TAKEOVER
        check "the service name is not attached yet" [ ! -e /dev/name/local/$SERVICE ]
        stop_proxy
        check "the orderly stop: exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
        wait_until 50 proxy_gone
        show_takeover
        expect_record phase TAKEOVER
        check "the three old replicas are running: the state is theirs ($(alive $OLD0 $OLD1 $OLD2))" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
        expect_svc_count 3 "the new replicas were stopped with their proxy: three counter_svc processes, the old ones"
        if again s31.proxy.1.term.c.log; then
            expect_log "the next proxy reads the survivors" '^tmr_proxy: keep: start=read$'
            expect_taken_over 0,1,2 3 "$T"
        fi
    fi
    kill_leftovers
fi

if only 2; then
    for FAULT in failset badset exitset hangset; do
        echo "== S31 part 2: a new replica fails while it is given the state ($FAULT) =="
        group s31.proxy.2.$FAULT.a.log 50 || continue
        kill_proxy
        if again s31.proxy.2.$FAULT.b.log -- -f ".r1.g2:$FAULT:1"; then
            # Before any request is sent: what replaced the replica must be the take-over's own check, not
            # the vote on the first request (review, finding 1).
            check "no request has been received yet (received=$(dstat received))" [ "$(dstat received)" = 0 ]
            check "slot 1 has the generation after the one that failed ($(dstat replica.1.gen)); the others their first new one ($(dstat replica.0.gen) $(dstat replica.2.gen))" \
                [ "$(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen)" = "2 3 2" ]
            expect_log "it is the third generation of slot 1 that was given the state and gave it back" \
                '^tmr_proxy: takeover: installed slot=1 gen=3 '
            expect_log_count "the second generation of slot 1 never did" '^tmr_proxy: takeover: installed slot=1 gen=2 ' 0
            expect_log "counter_svc says what it did" "^counter_svc: counter.r1.g2 .*SET_STATE"
            expect_taken_over 0,1,2 3 "$T"
            expect_dstat faults_detected 0
        fi
        kill_leftovers
    done
    echo "== S31 part 2: two new replicas keep the same wrong state: only the read-back can tell =="
    # badset flips the same bit in every replica. Two new replicas that hold the same wrong state would
    # agree with each other on the first request, and the vote would take the right one out.
    if group s31.proxy.2.same.a.log 50; then
        kill_proxy
        if again s31.proxy.2.same.b.log -- -f ".r1.g2:badset:1" -f ".r2.g2:badset:1"; then
            check "no request has been received yet (received=$(dstat received))" [ "$(dstat received)" = 0 ]
            check "slots 1 and 2 have the generation after the one that kept a wrong state ($(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen))" \
                [ "$(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen)" = "2 3 3" ]
            expect_log_count "neither replica that kept a wrong state was taken for installed" '^tmr_proxy: takeover: installed slot=[12] gen=2 ' 0
            expect_log_count "both said that they kept a wrong state" '^counter_svc: counter.r[12].g2 keeping a wrong state after SET_STATE$' 2
            expect_taken_over 0,1,2 3 "$T"
            expect_dstat faults_detected 0
            ./counter_client -s $SERVICE 20 >s31.client.2.log 2>&1
            check "20 requests after it: every answer right" grep -q ' correct=20 wrong=0 errors=0$' s31.client.2.log
            expect_dstat faults_detected 0
        fi
    fi
    kill_leftovers
fi

if only 3; then
    echo "== S31 part 3: a latched SAFE_STOP survives the restart, however the proxy ends =="
    if group s31.proxy.3a.log 50; then
        inject flip 0
        inject flip 1
        sleep 0.3
        kill_proxy
        if again s31.proxy.3b.log; then
            expect_log "the proxy's verdict" '^tmr_proxy: takeover: verdict=safe_stop reason=no_majority$'
            expect_latched no_majority
            for HOW in kill stop kill; do
                if [ $HOW = kill ]; then
                    kill_proxy
                else
                    stop_proxy
                    check "an orderly stop of a latched proxy: exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
                    wait_until 50 proxy_gone
                fi
                expect_record phase SAFE_STOP
                again s31.proxy.3c.log || break
                echo "-- started again after a $HOW --"
                expect_log "the proxy begins in SAFE_STOP" '^tmr_proxy: keep: start=safe_stop$'
                expect_log_count "it asks no survivor" '^tmr_proxy: takeover: survivor ' 0
                expect_latched no_majority
                check "the three survivors are left alone ($(alive $OLD0 $OLD1 $OLD2) running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
                expect_svc_count 3 "nothing was started"
            done
            echo "-- the operator's reset --"
            reset_group
            expect_dstat keep_phase SERVING
            expect_record phase SERVING
            expect_record starts 0
            check "the survivors were stopped ($(alive $OLD0 $OLD1 $OLD2) running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 0 ]
            expect_svc_count 3 "three new replicas"
            expect_totals 0
            ./counter_client $SERVICE 30 >s31.client.3.log 2>&1
            check "the new group serves: 30 requests, every answer right" grep -q ' correct=30 wrong=0 errors=0$' s31.client.3.log
            T=$(total_now)
            note_replicas
            kill_proxy
            if again s31.proxy.3d.log; then
                expect_taken_over 0,1,2 3 "$T"
            fi
        fi
    fi
    kill_leftovers
fi

if only 4; then
    echo "== S31 part 4: a running group enters SAFE_STOP; the proxy after it begins there =="
    if group s31.proxy.4a.log 50; then
        inject flip 0
        inject flip 1
        sleep 0.3
        OUT=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1 | head -1)
        check "the request that finds no majority is refused with EIO ($OUT)" sh -c "echo '$OUT' | grep -q 'Input/output error'"
        expect_dstat mode SAFE_STOP
        expect_record phase SAFE_STOP
        expect_record reason no_majority
        check "the latch has its line in the log" \
            grep -q '^tmr_proxy: keep: safe_stop latched reason=no_majority$' "$PLOG"
        kill_proxy
        if again s31.proxy.4b.log; then
            expect_log "the proxy begins in SAFE_STOP" '^tmr_proxy: keep: start=safe_stop$'
            expect_latched no_majority
            reset_group
            expect_record phase SERVING
            expect_svc_count 3 "after the reset: three replicas"
            expect_totals 0
        fi
    fi
    kill_leftovers
fi

if only 4; then
    echo "== S31 part 4: the latch is in the record at the instant before the first refusal =="
    # The log cannot show the order of the write and the refusal. The proxy is made to die at the instant
    # before it refuses the request that found no majority (its test hook "refusal"). What the record
    # says then is what was written before the refusal (review, finding 7 and r05).
    forget_group
    TMR_TEST_TAKEOVER_DIE=refusal
    export TMR_TEST_TAKEOVER_DIE
    start_keep s31.proxy.4c.log -X
    RC=$?
    unset TMR_TEST_TAKEOVER_DIE
    if [ $RC -eq 0 ]; then
        ./counter_client $SERVICE 50 >s31.client.tmp 2>&1
        inject flip 0
        inject flip 1
        sleep 0.3
        OUT=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1 | head -1)
        wait_until 100 proxy_gone || bad "the proxy did not die at the instant before its first refusal"
        wait "$PROXY" 2>/dev/null
        expect_log "the proxy died where the test asked" '^tmr_proxy: keep: test: dying at refusal$'
        check "the client was not refused: its proxy died first ($OUT)" sh -c "echo '$OUT' | grep -q 'failed: ' && ! echo '$OUT' | grep -q 'Input/output error'"
        check "the latch was written before the refusal: the record says SAFE_STOP, no_majority, at that instant (phase=$(record_value phase) reason=$(record_value reason))" \
            [ "$(record_value phase) $(record_value reason)" = "SAFE_STOP no_majority" ]
        if again s31.proxy.4d.log; then
            expect_log "the proxy after it begins in SAFE_STOP" '^tmr_proxy: keep: start=safe_stop$'
            expect_latched no_majority
        fi
    fi
    kill_leftovers
fi

if only 5; then
    echo "== S31 part 5a: the proxy is killed again and again with no request answered in between =="
    if group s31.proxy.5a.log 20; then
        expect_record starts 0
        K=1
        LATCHED=0
        while [ $K -le 6 ]; do
            kill_proxy
            again s31.proxy.5a.$K.log >/dev/null || break
            echo "-- kill $K: the proxy after it: mode=$(dstat mode) keep_starts=$(dstat keep_starts) $(grep '^tmr_proxy: keep: start=' "$PLOG")"
            if [ $K -le 5 ]; then
                check "start $K after a kill: the state is taken over (mode=$(dstat mode), keep_starts=$(dstat keep_starts))" \
                    [ "$(dstat mode)" = TRIPLEX -a "$(dstat keep_starts)" = "$K" ]
            else
                LATCHED=1
            fi
            K=$((K + 1))
        done
        check "six kills were done" [ $LATCHED -eq 1 ]
        expect_log "the sixth start finds the limit" '^tmr_proxy: keep: start=restart_budget$'
        expect_latched restart_budget
        expect_svc_count 3 "the replicas of the fifth take-over are left alone"
        kill_proxy
        if again s31.proxy.5a.7.log; then
            expect_latched restart_budget
            reset_group
            expect_record phase SERVING
            expect_record starts 0
            expect_svc_count 3 "after the reset: three replicas"
        fi
    fi
    kill_leftovers
    echo "== S31 part 5b: the same with one request answered after each start =="
    if group s31.proxy.5b.log 20; then
        K=1
        while [ $K -le 8 ]; do
            kill_proxy
            again s31.proxy.5b.$K.log >/dev/null || break
            ./counter_client -a 1 $SERVICE >/dev/null 2>&1
            K=$((K + 1))
        done
        check "eight kills, each followed by a start and a request" [ $K -eq 9 ]
        expect_dstat mode TRIPLEX
        expect_dstat keep_starts 0
        expect_totals $((T + 8))
    fi
    kill_leftovers
fi

if only 6; then
    echo "== S31 part 6: a second proxy beside a running one =="
    if group s31.proxy.6a.log 20; then
        SEQ=$(record_value seq)
        bounded 100 ./tmr_proxy -k "$KEEP" $SERVICE ./counter_svc >s31.proxy.6b.log 2>&1
        RC=$?
        sed 's/^/  | /' s31.proxy.6b.log
        check "the second proxy ended with status 3 (it was $RC)" [ $RC -eq 3 ]
        check "and says why" grep -q "another tmr_proxy holds the name tmr-proxy.$SERVICE; nothing was changed" s31.proxy.6b.log
        check "the record was not written (seq $(record_value seq), was $SEQ)" [ "$(record_value seq)" = "$SEQ" ]
        check "the replicas are those of the first proxy" [ "$(dstat replica.0.pid) $(dstat replica.1.pid) $(dstat replica.2.pid)" = "$OLD0 $OLD1 $OLD2" ]
        expect_svc_count 3 "three counter_svc processes"
        expect_dstat mode TRIPLEX
        ./counter_client -s $SERVICE 20 >s31.client.6.log 2>&1
        check "the first proxy serves on: 20 requests, every answer right" grep -q ' correct=20 wrong=0 errors=0$' s31.client.6.log
    fi
    kill_leftovers
fi

if only 8; then
    echo "== S31 part 8: a second proxy that opened the record before the first one died acts on what the record says when it has the lock =="
    # The second proxy is held, by its test hook, between opening the record and taking the lock. Meanwhile
    # the first proxy replaces a replica, which changes the record, and is killed. The second proxy must act
    # on the record as it is then: three survivors, slot 1's the second generation (review, finding 6).
    if group s31.proxy.8a.log 20; then
        FIRST=$PROXY
        TMR_TEST_KEEP_WAIT_MS=5000 ./tmr_proxy -X -k "$KEEP" $SERVICE ./counter_svc >s31.proxy.8b.log 2>&1 &
        SECOND=$!
        sleep 0.5
        check "the second proxy is waiting, and the first serves (second: pid $SECOND)" [ -e "/proc/$SECOND" -a "$(dstat mode)" = TRIPLEX ]
        inject kill 1
        wait_until 100 dstat_is resyncs_completed 1 || bad "slot 1 was not replaced (mode=$(dstat mode))"
        ./counter_client -s $SERVICE 20 >s31.client.tmp 2>&1
        T=$(total_now)
        note_replicas
        expect_record owners 7
        kill -KILL "$FIRST"
        wait "$FIRST" 2>/dev/null
        PROXY=$SECOND
        PLOG=s31.proxy.8b.log
        if wait_until 150 test -e /dev/name/local/$SERVICE; then
            show_takeover
            expect_log "it read slot 1's second generation, which the record named only after it had opened the file" \
                '^tmr_proxy: takeover: survivor slot=1 gen=2 pid=[0-9]+ digest=[0-9a-f]{16}$'
            expect_taken_over 0,1,2 3 "$T"
        else
            bad "the second proxy did not take the group over (exit status $(wait $SECOND 2>/dev/null; echo $?)): $(tail -2 s31.proxy.8b.log | tr '\n' ' ')"
        fi
    fi
    kill_leftovers
fi

if only 9; then
    echo "== S31 part 9: a worker of a proxy that is going cannot reach the voter: no latch, no replica stopped =="
    # A worker that could not send its pulse to the voter while the proxy was going logged a fatal error, and
    # what followed that line with -k was SAFE_STOP in the record and the replicas stopped: a crash, which
    # -k is there to survive, would end the service. The pulse is made to fail here by the test hook, with
    # the group serving.
    forget_group
    # 24: the first client's 20 requests and its two first messages, and the message that reads the total.
    TMR_TEST_TAKEOVER_DIE=pulse:24
    export TMR_TEST_TAKEOVER_DIE
    start_keep s31.proxy.9a.log -X
    RC=$?
    unset TMR_TEST_TAKEOVER_DIE
    if [ $RC -eq 0 ]; then
        ./counter_client $SERVICE 20 >s31.client.tmp 2>&1 || bad "the first client failed: $(tail -2 s31.client.tmp | tr '\n' ' ')"
        T=$(total_now)
        note_replicas
        OUT=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1 | head -1)
        wait_until 100 proxy_gone || bad "the proxy whose worker could not reach the voter did not end"
        wait "$PROXY" 2>/dev/null
        expect_log "the pulse failed where the test asked" '^tmr_proxy: keep: test: the pulse to the voter fails$'
        check "the proxy logged no fatal error" sh -c "! grep -q '^tmr_proxy: fatal' $PLOG"
        check "no latch was written: the record says SERVING (phase=$(record_value phase) reason=$(record_value reason))" \
            [ "$(record_value phase)" = SERVING ]
        check "the three replicas are running: the state is theirs ($(alive $OLD0 $OLD1 $OLD2))" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
        if again s31.proxy.9b.log; then
            expect_log "the proxy after it reads the survivors" '^tmr_proxy: keep: start=read$'
            expect_log "the take-over was completed" '^tmr_proxy: takeover completed: mode=TRIPLEX '
            T2=$(total_now)
            check "the state taken over is what the clients were told, $T, or one request more, the one without an answer ($T2)" \
                [ "$T2" = "$T" -o "$T2" = "$((T + 1))" ]
            expect_totals "$T2"
            expect_svc_count 3 "three counter_svc processes are running"
        fi
    fi
    kill_leftovers
fi

if only 9; then
    echo "== S31 part 9: the same pulse fails with an error that does not say that the channel is gone: the latch, as for every error of the proxy's own =="
    # The second addendum, open finding 2: only an error that means "this proxy is going" may end the proxy
    # without a latch. Any other is an error of the proxy's own, and one that comes back after every
    # take-over must be stopped by the latch, whatever the launcher does. The hook's 11 is EAGAIN.
    forget_group
    TMR_TEST_TAKEOVER_DIE=pulse:24:11
    export TMR_TEST_TAKEOVER_DIE
    start_keep s31.proxy.9c.log -X
    RC=$?
    unset TMR_TEST_TAKEOVER_DIE
    if [ $RC -eq 0 ]; then
        ./counter_client $SERVICE 20 >s31.client.tmp 2>&1 || bad "the first client failed: $(tail -2 s31.client.tmp | tr '\n' ' ')"
        T=$(total_now)
        OUT=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1 | head -1)
        wait_until 100 proxy_gone || bad "the proxy whose worker's pulse failed did not end"
        wait "$PROXY" 2>/dev/null
        expect_log "the pulse failed where the test asked" '^tmr_proxy: keep: test: the pulse to the voter fails$'
        expect_log "the proxy says that it ends by an error of its own" '^tmr_proxy: fatal: worker: MsgSendPulse to the voter: '
        expect_log "the latch is written on the way out" '^tmr_proxy: keep: safe_stop latched reason=fatal$'
        expect_record phase SAFE_STOP
        expect_record reason fatal
        if again s31.proxy.9d.log; then
            expect_log "the proxy after it begins in SAFE_STOP" '^tmr_proxy: keep: start=safe_stop$'
            expect_latched fatal
        fi
    fi
    kill_leftovers
fi

if only 11; then
    echo "== S31 part 11: two workers held between their note and their pulse: every answer is the replicas' =="
    # The review's third addendum. A worker notes the time at which it had its replica's answer, then sends
    # its DONE pulse. At a deadline the voter takes the answers that were noted in time, and the request can
    # be decided, its entry freed and given to the next request before such a worker has sent its pulse.
    # The workers of slots 0 and 1 are held here, by the test hook, for 120 ms after their note of seq 300;
    # the request deadline is 100 ms; slots 0 and 1 take 20 ms over each request. A pulse that named the
    # next request would make two zero-filled buffers the answer to it.
    forget_group
    TMR_TEST_WORKER_HOLD=300:01:120
    export TMR_TEST_WORKER_HOLD
    start_keep s31.proxy.11.log -X -- -f ".r0.:lag:0:20" -f ".r1.:lag:0:20"
    RC=$?
    unset TMR_TEST_WORKER_HOLD
    if [ $RC -eq 0 ]; then
        bounded 900 ./counter_client -u 0:20 $SERVICE 600 >s31.client.11.log 2>&1
        grep '^counter_client: request .* wrong' s31.client.11.log | head -5 | sed 's/^/  | /'
        expect_log_count "both workers were held where the test asked" '^tmr_proxy: test: the worker of slot [01] is held 120 ms after the answer of its replica to seq 300, before its DONE pulse$' 2
        check "the client: every one of its 600 requests answered right ($(grep '^counter_client: requests=' s31.client.11.log | tail -1))" \
            grep -q '^counter_client: requests=600 correct=600 wrong=0 errors=0$' s31.client.11.log
        expect_log_count "no replica was taken out as a mismatch" '^tmr_proxy: fault: .* kind=mismatch' 0
        expect_log_count "no DONE pulse matched no open job" '^tmr_proxy: ignored a DONE pulse' 0
        expect_dstat faults_detected 0
        expect_dstat mode TRIPLEX
        expect_totals 600
        stop_proxy
    fi
    kill_leftovers
fi

if only 10; then
    echo "== S31 part 10: the record's file is slow while a replica is repaired: answers that came in time are not late =="
    # With -k the voter writes the record at each step of a repair. While it does, a request is out, its
    # replicas answer, and the request deadline passes. When the voter looked again, the code before
    # the fix acted on the deadline before it looked at the answers already in: the replicas that had
    # answered in time were taken out as late, and the group ended in SAFE_STOP. Every
    # write of the record is made to take 150 ms longer here (the deadline is 100 ms); one replica is slow
    # by 2 ms, as in S33's round; three clients send without a pause; one replica is killed.
    forget_group
    TMR_TEST_KEEP_PUT_MS=150
    export TMR_TEST_KEEP_PUT_MS
    start_keep s31.proxy.10.log -X -- -f ".r1.:lag:0:2"
    RC=$?
    unset TMR_TEST_KEEP_PUT_MS
    if [ $RC -eq 0 ]; then
        PIDS=
        for C in 0 1 2; do
            ./counter_client -p 10 -u $((20 * C)):20 $SERVICE 0 >s31.client.10.$C.log 2>&1 &
            PIDS="$PIDS $!"
        done
        wait_until 300 sh -c "grep -q '^progress' s31.client.10.0.log && grep -q '^progress' s31.client.10.1.log && grep -q '^progress' s31.client.10.2.log" \
            || bad "the three clients did not all get going"
        for ROUND in 1 2 3; do
            BEFORE=$(dstat resyncs_completed)
            inject kill 0
            if wait_until 300 sh -c "[ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ] && [ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" -gt $BEFORE ]"; then
                ok "kill $ROUND of slot 0 was repaired: the group is in TRIPLEX again"
            else
                bad "kill $ROUND of slot 0 was not repaired (mode=$(dstat mode) states: $(dstat replica.0.state) $(dstat replica.1.state) $(dstat replica.2.state)); the proxy's last lines: $(grep -E '^tmr_proxy: (fault|keep|no majority|failed)' "$PLOG" | tail -6 | cut -c12-140 | tr '\n' '/')"
                break
            fi
        done
        kill -TERM $PIDS 2>/dev/null
        for P in $PIDS; do
            wait_client "$P" 100
        done
        expect_log_count "no replica was taken out as late" '^tmr_proxy: fault: .* kind=timeout' 0
        expect_dstat faults_detected 3
        expect_dstat mode TRIPLEX
        expect_dstat keep_phase SERVING
        for C in 0 1 2; do
            check "client $C: every answer right, no request refused ($(grep '^counter_client: requests=' s31.client.10.$C.log | tail -1))" \
                sh -c "grep '^counter_client: requests=' s31.client.10.$C.log | tail -1 | grep -q ' wrong=0 errors=0\$'"
        done
        stop_proxy
    fi
    kill_leftovers
fi

if only 7; then
    echo "== S31 part 7: a proxy that ends by a fatal error leaves the latch =="
    forget_group
    TMR_TEST_TAKEOVER_DIE=fatal
    export TMR_TEST_TAKEOVER_DIE
    start_keep s31.proxy.7a.log -X
    RC=$?
    unset TMR_TEST_TAKEOVER_DIE
    if [ $RC -eq 0 ]; then
        ./counter_client -a 1 $SERVICE >/dev/null 2>&1
        wait_until 100 proxy_gone || bad "the proxy did not end by its fatal error"
        wait "$PROXY"
        check "the proxy ended with a status that is not 0 (it was $?)" [ $? -ne 0 ]
        show_takeover
        expect_log "the latch is written on the way out" '^tmr_proxy: keep: safe_stop latched reason=fatal$'
        expect_record phase SAFE_STOP
        expect_record reason fatal
        if again s31.proxy.7b.log; then
            expect_log "the proxy begins in SAFE_STOP" '^tmr_proxy: keep: start=safe_stop$'
            expect_latched fatal
            reset_group
            expect_record phase SERVING
            expect_totals 0
        fi
    fi
    kill_leftovers
fi

finish S31
