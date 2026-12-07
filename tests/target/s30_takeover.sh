#!/bin/sh
# S30: a proxy that is killed and started again takes the state back from the replicas the dead proxy left
# (tmr_proxy -k <record>; PLAN.md 13.13). It does not adopt them: it asks each for a digest of its state,
# takes the state two of them agree on, gives it to three new replicas, checks what they hold, and only
# then stops the old ones. The group is TRIPLEX again or it is in SAFE_STOP, never anything between.
#
# The test script is the launcher: it kills the proxy (SIGKILL) and starts it again.
#
#   part 1  nothing in flight, all three agree: the total is kept, three new processes, the old ones gone,
#           and the group serves on. An orderly stop (SIGTERM) then ends the group and the record says so
#   part 2  two agree and one differs: one survivor's state was corrupted (SIGUSR2) before the proxy died,
#           each slot in turn; and a survivor that gives the right digest and then bytes that do not match
#           it, each slot in turn: it is not counted and its bytes are not the ones installed
#   part 3  one survivor is missing: (a) it died after the proxy; (b) it is frozen and does not answer
#   part 4  under load: two clients that reconnect (counter_client -K). Each sees one request without an
#           answer, opens the name again, and finds its count right: no answer wrong, none lost or doubled
#           that the client could not account for; the total is what the clients account for
#   part 5  a request in flight when the proxy dies: (a) two replicas had applied it: it stays applied;
#           (b) one had: it is not applied. The client is told which by its next answer, and both are right.
#           (The proxy is made to die at that point by its test hook; a signal cannot be aimed there.)
#   part 6  fewer than two agree: SAFE_STOP, nothing started, the survivors left alone, every request
#           refused. (a) all three differ; (b) one survivor only; (c) two of the names are held by
#           processes the dead proxy did not start, which agree with each other: they are not counted
#   part 7  the group was in DUPLEX: (a) the two agree: TRIPLEX again; (b) a request was in flight and one
#           of the two had applied it: SAFE_STOP, because two that differ are not a majority
#   part 8  a resync was half done: the replica that was being given the state is not asked; the two it
#           was being copied from are. While the source was read (slowget), and while it was written (slowset)
#   part 10 a process the record names that the new proxy cannot check (it has no name yet) is left alone,
#           and the log says so; the take-over goes on with the two that held the state
#   part 9  with -k the proxy has one request open at a time, so that the replicas never differ by more
#           than one request: a second request is not taken while a replica has not answered the first
#
# S30_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

only() {
    [ -z "${S30_ONLY:-}" ] && return 0
    case ",$S30_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

# On a target with no policy in force none of this can be checked: tmr_proxy -k does not start there, and
# S32 checks that it says so. The test says so and passes; with S30_NEED_POLICY=1 it fails there instead,
# which is what the mutation test asks for: a planted defect cannot be seen where the option cannot run.
if ! policy_in_force; then
    echo "== S30: no security policy is in force on this target: tmr_proxy -k does not start here (S32), and nothing of S30 can be checked =="
    echo "   $(./policy_probe id 2>&1)"
    [ -n "${S30_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    finish S30
fi

total_now() {
    ./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p'
}

show_takeover() {
    grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
}

# group <log> <requests> [options...]: a new group with -k that has answered that many requests. Sets T.
group() {
    g_log=$1
    g_n=$2
    shift 2
    forget_group
    start_keep "$g_log" "$@" || return 1
    if [ "$g_n" -gt 0 ]; then
        ./counter_client $SERVICE "$g_n" >s30.client.tmp 2>&1 || bad "the first client failed: $(tail -2 s30.client.tmp | tr '\n' ' ')"
    fi
    T=$(total_now)
    note_replicas
    return 0
}

# again <log> [options...]: the launcher starts the proxy again
again() {
    start_keep "$@"
    ag_rc=$?
    show_takeover
    return $ag_rc
}

# start_with_hook <hook> <log> [options...]: start_keep with the proxy's test hook set
start_with_hook() {
    TMR_TEST_TAKEOVER_DIE=$1
    export TMR_TEST_TAKEOVER_DIE
    shift
    sh_log=$1
    shift
    start_keep "$sh_log" -X "$@"
    sh_rc=$?
    unset TMR_TEST_TAKEOVER_DIE
    return $sh_rc
}

# proxy_ended: for wait_until
proxy_ended() {
    ! running "$PROXY"
}

if only 1; then
    echo "== S30 part 1: the proxy is killed with nothing in flight; all three replicas agree =="
    if group s30.proxy.1a.log 50; then
        expect_log "the option is on and the record is new" "^tmr_proxy: keep: record=$KEEP phase=NONE starts=0 budget=5 owners=0\$"
        expect_log "a new group is formed" '^tmr_proxy: keep: start=form$'
        expect_dstat keep_phase SERVING
        expect_record phase SERVING
        check "the record is root's and nobody else may read or write it ($(ls -l "$KEEP" | cut -c1-10) $(ls -ln "$KEEP" | awk '{ print $3 }'))" \
            sh -c "ls -ln '$KEEP' | grep -q '^-rw------- *[0-9]* *0 '"
        kill_proxy
        echo "-- the proxy (pid $PROXY) was killed with SIGKILL; total=$T; replicas $OLD0 $OLD1 $OLD2 --"
        expect_svc_count 3 "after the kill: three replicas (the proxy leaves its replicas)"
        expect_record phase SERVING
        if again s30.proxy.1b.log; then
            expect_log "the record is read" "^tmr_proxy: keep: record=$KEEP phase=SERVING starts=0 budget=5 owners=7\$"
            expect_log "the survivors are read" '^tmr_proxy: keep: start=read$'
            expect_log_count "each of the three survivors gave a digest" '^tmr_proxy: takeover: survivor slot=[012] gen=1 pid=[0-9]+ digest=[0-9a-f]{16}$' 3
            expect_taken_over 0,1,2 3 "$T"
            check "the new replicas have the next generation (generations $(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen), were $OLDGEN)" \
                [ "$(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen)" = "2 2 2" ]
            expect_log_count "each old replica was stopped only after the record was committed" '^tmr_proxy: takeover: survivor slot=[012] pid=[0-9]+ stopped$' 3
            check "the commit comes before the first stop in the log" \
                sh -c "[ \$(grep -n '^tmr_proxy: takeover: committed' $PLOG | head -1 | cut -d: -f1) -lt \$(grep -n '^tmr_proxy: takeover: survivor .* stopped' $PLOG | head -1 | cut -d: -f1) ]"
            ./counter_client -s $SERVICE 50 >s30.client.1b.log 2>&1
            check "the group serves on: 50 more requests, every answer right" grep -q ' correct=50 wrong=0 errors=0$' s30.client.1b.log
            expect_dstat keep_starts 0
            expect_record starts 0
            expect_totals "$(total_now)"
            stop_proxy
            check "an orderly stop: exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
            expect_record phase ENDED
            expect_svc_count 0 "no replica is left"
            if again s30.proxy.1c.log; then
                expect_log "after an orderly stop a new group is formed" '^tmr_proxy: keep: start=form$'
                expect_totals 0
                expect_dstat takeovers 0
            fi
        fi
    fi
    kill_leftovers
fi

if only 2; then
    # Each slot in turn is the one that differs: the state that is taken must be that of the two others,
    # whichever of the three is asked first (review, finding 2).
    for BAD in 0 1 2; do
        echo "== S30 part 2: two agree and one differs: slot $BAD's state is corrupted =="
        if group s30.proxy.2a.$BAD.log 50; then
            inject flip $BAD
            sleep 0.3
            check "the replica of slot $BAD holds another total now ($(replica_total $BAD), the others $T)" [ "$(replica_total $BAD)" != "$T" ]
            kill_proxy
            if again s30.proxy.2b.$BAD.log; then
                GOOD=$(others $BAD)
                DB=$(sed -n "s/^tmr_proxy: takeover: survivor slot=$BAD .* digest=//p" $PLOG)
                DG=$(sed -n "s/^tmr_proxy: takeover: survivor slot=${GOOD% *} .* digest=//p" $PLOG)
                check "the survivor of slot $BAD gave another digest ($DB) than that of slot ${GOOD% *} ($DG)" [ -n "$DB" -a -n "$DG" -a "$DB" != "$DG" ]
                expect_taken_over "${GOOD% *},${GOOD#* }" 3 "$T"
            fi
        fi
        kill_leftovers
    done
    # A survivor whose bytes are not what its own digest says: it gives the right digest and then a state
    # with one bit wrong (counter_svc's badget at its second read; the first read is the DIGEST). It must
    # not count, and its bytes must not be the ones that are installed.
    for BAD in 0 1 2; do
        echo "== S30 part 2: the survivor of slot $BAD gives bytes that do not match its own digest =="
        if group s30.proxy.2c.$BAD.log 50 -- -f ".r$BAD.g1:badget:2"; then
            kill_proxy
            if again s30.proxy.2d.$BAD.log; then
                GOOD=$(others $BAD)
                expect_log "it is not counted" "^tmr_proxy: takeover: survivor slot=$BAD gen=1 pid=[0-9]+ absent kind=bad_state\$"
                check "counter_svc says that it gave a wrong state" grep -q "^counter_svc: counter.r$BAD.g1 .*GET_STATE" s30.proxy.2c.$BAD.log
                expect_taken_over "${GOOD% *},${GOOD#* }" 2 "$T"
            fi
        fi
        kill_leftovers
    done
fi

if only 3; then
    echo "== S30 part 3a: one survivor died after the proxy =="
    if group s30.proxy.3a.log 50; then
        kill_proxy
        kill -KILL "$OLD2"
        wait_until 50 test ! -e "/proc/$OLD2"
        if again s30.proxy.3b.log; then
            expect_log "the survivor of slot 2 is missing" '^tmr_proxy: takeover: survivor slot=2 gen=1 pid=[0-9]+ absent kind=no_name$'
            expect_taken_over 0,1 2 "$T"
        fi
    fi
    kill_leftovers
    echo "== S30 part 3b: one survivor is frozen and does not answer =="
    if group s30.proxy.3c.log 50; then
        kill_proxy
        kill -STOP "$OLD0"
        if again s30.proxy.3d.log; then
            expect_log "the survivor of slot 0 does not answer" '^tmr_proxy: takeover: survivor slot=0 gen=1 pid=[0-9]+ absent kind=no_answer$'
            expect_taken_over 1,2 2 "$T"
        fi
        kill -CONT "$OLD0" 2>/dev/null
    fi
    kill_leftovers
fi

if only 4; then
    echo "== S30 part 4: the proxy is killed under two clients that reconnect =="
    if group s30.proxy.4a.log 0; then
        ./counter_client -K -u 0:20 -w 1000 $SERVICE 0 >s30.client.4a.log 2>&1 &
        CA=$!
        ./counter_client -K -u 20:20 -w 1500 $SERVICE 0 >s30.client.4b.log 2>&1 &
        CB=$!
        wait_until 300 progress_past s30.client.4a.log 300 || bad "the first client did not reach 300 requests"
        note_replicas
        kill_proxy
        echo "-- the proxy was killed; the clients' last lines: '$(last_progress s30.client.4a.log)' '$(last_progress s30.client.4b.log)' --"
        if again s30.proxy.4b.log; then
            AT=$(progress_of s30.client.4a.log)
            wait_until 300 progress_past s30.client.4a.log $((AT + 300)) || bad "the first client did not go on after the restart"
            kill -TERM $CA $CB
            wait_client $CA 100
            wait_client $CB 100
            SUM=0
            for L in s30.client.4a.log s30.client.4b.log; do
                grep -v '^progress' $L | sed 's/^/  | /'
                client_counts $L
                check "$L: no wrong answer (requests=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" [ "$C_WRONG" = 0 -a "${C_CORRECT:-0}" -gt 0 ]
                check "$L: one request without an answer, one reconnect" grep -q '^counter_client: reconnects=1 in_doubt=1 in_doubt_applied=[01]$' $L
                check "$L: every request but that one was answered right" [ "$C_CORRECT" -eq $((C_SENT - 1)) -a "$C_ERRORS" = 1 ]
                check "$L: PASS" grep -q '^PASS$' $L
                SUM=$((SUM + $(client_acked $L)))
            done
            expect_taken_over '[012,]+' '[23]' "$SUM"
        fi
    fi
    kill_leftovers
fi

# in_flight <part> <slots that apply the request> <expected agree list> <applied: 1 or 0>
in_flight() {
    echo "== S30 part $1: a request is in flight when the proxy dies; the replicas of slot(s) $2 had applied it =="
    forget_group
    start_with_hook "request:20:$2" s30.proxy.$1a.log || return
    note_replicas
    ./counter_client -K -u 0:20 $SERVICE 40 >s30.client.$1.log 2>&1 &
    if_c=$!
    wait_until 100 proxy_ended || bad "the proxy did not die at its 20th request"
    wait "$PROXY" 2>/dev/null
    expect_log "the proxy died where the test asked" '^tmr_proxy: keep: test: dying at request:20:'
    wait_until 100 proxy_gone || bad "after the kill, proxy_gone does not hold"
    if again s30.proxy.$1b.log; then
        wait_client $if_c 200
        grep -v '^progress' s30.client.$1.log | sed 's/^/  | /'
        check "the client: 40 requests, 39 answered right, 1 without an answer, 0 wrong" \
            grep -q '^counter_client: requests=40 correct=39 wrong=0 errors=1$' s30.client.$1.log
        check "the client was told by its next answer that the request without an answer was $([ "$4" = 1 ] || echo not) applied" \
            grep -q "^counter_client: reconnects=1 in_doubt=1 in_doubt_applied=$4\$" s30.client.$1.log
        expect_taken_over "$3" 3 $((39 + $4))
    else
        kill -KILL $if_c 2>/dev/null
    fi
    kill_leftovers
}

if only 5; then
    in_flight 5a 01 0,1 1
    in_flight 5b 2 0,1 0
fi

# expect_safe_stop_start <reason> <survivors expected to be left>
expect_safe_stop_start() {
    expect_log "the proxy's verdict" "^tmr_proxy: takeover: verdict=safe_stop reason=$1\$"
    expect_log "the latch is written" "^tmr_proxy: keep: safe_stop latched reason=$1\$"
    expect_latched "$1"
    expect_dstat takeovers 0
    ess_left=0
    for ess_p in $OLD0 $OLD1 $OLD2; do
        [ "${ess_p:-0}" -gt 0 ] && [ -e "/proc/$ess_p" ] && ess_left=$((ess_left + 1))
    done
    check "the survivors are left alone ($ess_left of the old replicas are running, expected $2)" [ "$ess_left" -eq "$2" ]
}

if only 6; then
    echo "== S30 part 6a: all three differ =="
    if group s30.proxy.6a.log 50; then
        inject flip 0
        inject flip 1
        sleep 0.3
        kill_proxy
        if again s30.proxy.6b.log; then
            expect_safe_stop_start no_majority 3
            expect_svc_count 3 "nothing was started: three counter_svc processes, the old ones"
        fi
    fi
    kill_leftovers
    echo "== S30 part 6b: one survivor only =="
    if group s30.proxy.6c.log 50; then
        kill_proxy
        kill -KILL "$OLD0" "$OLD1"
        wait_until 50 test ! -e "/proc/$OLD0" -a ! -e "/proc/$OLD1"
        if again s30.proxy.6d.log; then
            expect_safe_stop_start too_few 1
            expect_svc_count 1 "nothing was started: one counter_svc process, the survivor"
        fi
    fi
    kill_leftovers
    echo "== S30 part 6c: two of the replicas' names are held by processes the dead proxy did not start =="
    if group s30.proxy.6e.log 50; then
        kill_proxy
        kill -KILL "$OLD1" "$OLD2"
        wait_until 50 test ! -e /dev/name/local/$SERVICE.r1.g1 -a ! -e /dev/name/local/$SERVICE.r2.g1
        # Two strangers at the names of the dead replicas, holding the same state (a total of 0), and made
        # so that they would answer the new proxy's read: each has the replicas' type, was started by a
        # process with the proxy's type (ctl_client -r, a relay), and has had from that parent
        # the message a proxy with -k sends (KEEP, op 5). Two that agree: if they were counted, their state would be taken.
        for I in 1 2; do
            on -u 990 -T tmr_proxy_t ./ctl_client -r $SERVICE.r$I.g1 ./counter_svc $SERVICE.r$I.g1 >s30.stranger.$I.log 2>&1 &
        done
        wait_until 50 test -e /dev/name/local/$SERVICE.r1.g1.via -a -e /dev/name/local/$SERVICE.r2.g1.via \
            || bad "the strangers did not attach the names"
        for I in 1 2; do
            expect_ctl 'ping: status=0 magic=ok version=1 state_max=65536' $SERVICE.r$I.g1.via ping
            expect_ctl 'raw: status=0' $SERVICE.r$I.g1.via raw 5 0 0
            STRANGER=$(bounded 100 on -u 990 -T tmr_proxy_t ./ctl_client $SERVICE.r$I.g1 digest 2>&1 | head -1)
            check "the stranger at $SERVICE.r$I.g1 answers a read from a process with the proxy's type ($STRANGER)" \
                sh -c "echo '$STRANGER' | grep -q '^ctl_client: digest: status=0 digest='"
        done
        if again s30.proxy.6f.log; then
            expect_log_count "the strangers are told from the replicas by their pids" \
                '^tmr_proxy: takeover: survivor slot=[12] gen=1 pid=[0-9]+ absent kind=other_pid$' 2
            expect_safe_stop_start too_few 1
            check "the group's state was not replaced by the strangers': the survivor still holds $T ($(total_of_pid "$OLD0" $SERVICE.r0.g1 s30.proxy.6e.log))" \
                [ "$(total_of_pid "$OLD0" $SERVICE.r0.g1 s30.proxy.6e.log)" = "$T" ]
            expect_svc_count 3 "the strangers were left alone: three counter_svc processes"
        fi
    fi
    kill_leftovers
fi

if only 7; then
    echo "== S30 part 7a: the group was in DUPLEX =="
    if group s30.proxy.7a.log 50 -n 2 -- -f ".r1.:exit:1"; then
        inject kill 1
        wait_until 100 dstat_is replica.1.state FAILED || bad "slot 1 was not given up (state $(dstat replica.1.state))"
        expect_dstat mode DUPLEX
        ./counter_client -s $SERVICE 50 >s30.client.7a.log 2>&1
        T=$(total_now)
        note_replicas
        expect_record owners 5
        kill_proxy
        if again s30.proxy.7b.log; then
            expect_log "the record says who held the state" "^tmr_proxy: keep: record=$KEEP phase=SERVING starts=0 budget=5 owners=5\$"
            expect_log_count "the two that held the state gave a digest" '^tmr_proxy: takeover: survivor slot=[02] gen=1 pid=[0-9]+ digest=[0-9a-f]{16}$' 2
            expect_taken_over 0,2 2 "$T"
        fi
    fi
    kill_leftovers
    echo "== S30 part 7b: DUPLEX, and a request in flight that one of the two had applied =="
    forget_group
    if start_with_hook "request:80:0" s30.proxy.7c.log -n 2 -- -f ".r1.:exit:1"; then
        ./counter_client $SERVICE 10 >s30.client.tmp 2>&1
        inject kill 1
        wait_until 100 dstat_is replica.1.state FAILED || bad "slot 1 was not given up (state $(dstat replica.1.state))"
        note_replicas
        ./counter_client -K -u 0:20 $SERVICE 100 >s30.client.7b.log 2>&1 &
        C=$!
        wait_until 100 proxy_ended || bad "the proxy did not die at its 80th request"
        wait "$PROXY" 2>/dev/null
        wait_until 100 proxy_gone || bad "after the kill, proxy_gone does not hold"
        if again s30.proxy.7d.log; then
            expect_safe_stop_start no_majority 2
            wait_client $C 300
            grep -v '^progress' s30.client.7b.log | sed 's/^/  | /'
            client_counts s30.client.7b.log
            check "the client had no wrong answer: every request after the restart was refused (wrong=$C_WRONG errors=$C_ERRORS)" \
                [ "$C_WRONG" = 0 -a "${C_ERRORS:-0}" -gt 1 ]
        else
            kill -KILL $C 2>/dev/null
        fi
    fi
    kill_leftovers
fi

# half_resync <part> <counter_svc fault> <what>
half_resync() {
    echo "== S30 part $1: the proxy is killed in the middle of a resync, $3 =="
    group s30.proxy.$1a.log 50 -R 10000 -- -f "$2" || return
    inject kill 1
    if ! wait_until 100 resync_at "${4}" 1 2; then
        bad "no resync of slot 1 generation 2 was seen at the step $4 (resync_step=$(dstat resync_step))"
        kill_leftovers
        return
    fi
    note_replicas
    expect_record owners 5
    kill_proxy
    if again s30.proxy.$1b.log; then
        expect_log "the replica that was being given the state is not asked" \
            '^tmr_proxy: takeover: slot=1 gen=2 pid=[0-9]+ did not hold the state; it is stopped with the others$'
        expect_taken_over 0,2 2 "$T"
    fi
    kill_leftovers
}

if only 8; then
    half_resync 8a ".r0.:slowget:1:3000" "while the state is read from a healthy replica" snapshot
    half_resync 8b ".r1.g2:slowset:1:3000" "while the state is written to the new one" install
fi

if only 10; then
    echo "== S30 part 10: a process the record names that cannot be checked is left alone =="
    # Slot 1's second replica is started and never registers its name (counter_svc's stall). The proxy is
    # killed while it waits for it. The record names that process, and nothing leads to it: no name. The
    # next proxy takes the state over from the two that held it, and must not stop a process it could not
    # check (review, finding 8 and r09).
    if group s30.proxy.10a.log 50 -t 30000 -- -f ".r1.:stall:1"; then
        inject kill 1
        wait_until 100 dstat_is replica.1.state RESTARTING || bad "slot 1 was not started again (state $(dstat replica.1.state))"
        wait_until 50 sh -c "[ \"\$(sed -n 's/^replica.1.pid=//p' $STATUS)\" -gt 0 ]" || bad "the new replica of slot 1 has no pid"
        STALLED=$(dstat replica.1.pid)
        T=$(total_now)
        OLD0=$(dstat replica.0.pid)
        OLD1=
        OLD2=$(dstat replica.2.pid)
        sleep 0.3
        check "the record names the process that has no name (pid $STALLED)" sh -c "tr '\\000' '\\n' <$KEEP | grep -q '^pid=[0-9]*,$STALLED,'"
        kill_proxy
        if again s30.proxy.10b.log; then
            expect_log "the proxy says that it could not check it" \
                "^tmr_proxy: takeover: slot=1 gen=2 pid=$STALLED cannot be checked \\([a-z_]+\\); left alone\$"
            expect_log "the proxy's verdict" '^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=0,2 of survivors=2$'
            expect_log "the take-over was completed" '^tmr_proxy: takeover completed: mode=TRIPLEX '
            check "the process that could not be checked was left alone (pid $STALLED)" [ -e "/proc/$STALLED" ]
            check "the two that held the state are gone" [ ! -e "/proc/$OLD0" -a ! -e "/proc/$OLD2" ]
            expect_svc_count 4 "four counter_svc processes: the three new ones and the one that was left alone"
            expect_totals "$T"
        fi
    fi
    kill_leftovers
fi

if only 9; then
    echo "== S30 part 9: with -k one request is open at a time =="
    if group s30.proxy.9.log 10 -d 3000; then
        R0=$(dstat received)
        inject stop 0
        for I in 1 2 3; do
            ./counter_client -a 1 $SERVICE >s30.client.9.$I.log 2>&1 &
            sleep 0.1
        done
        sleep 1
        check "one request was taken and decided by the two that answer, and no second one while the third has not answered (received $(($(dstat received) - R0)), voted=$(dstat voted))" \
            [ $(($(dstat received) - R0)) -eq 1 ]
        wait_until 150 dstat_is resyncs_completed 1 || bad "the frozen replica was not replaced (mode=$(dstat mode))"
        sleep 0.5
        slay -f -Q -s SIGKILL counter_client >/dev/null 2>&1
        N=$(cat s30.client.9.1.log s30.client.9.2.log s30.client.9.3.log | grep -c '^add=1 total=')
        check "when the frozen replica has been replaced, all three requests are answered ($N)" [ "$N" -eq 3 ]
    fi
    kill_leftovers
    kill -CONT "$OLD0" 2>/dev/null
fi

finish S30
