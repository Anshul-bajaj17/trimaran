#!/bin/sh
# S24: the operator's file /dev/tmr/<group>/ctl (PLAN.md 2.8, stage 6).
# Added on 25 November 2026.
#
# Two things in the proxy are ended only by an operator: a slot that was
# given up (FAILED), and SAFE_STOP. Until this file existed the operator's
# only means was to restart the proxy. One command per write:
#
#   reset           a FAILED slot may be started again. In SAFE_STOP: the
#                   group is formed anew from three new replicas, and the
#                   state the service had is given up
#   restart <slot>  a FAILED slot may be started again; a healthy replica is
#                   replaced, with the state of the two others, if the group
#                   has three healthy replicas and can give a state
#
#   part 1  the file: write-only and for root, nothing to read, a write that
#           is not a command fails and reaches nobody, a reset with nothing
#           to reset changes nothing, and the file goes with its proxy
#   part 2  "restart <slot>" in TRIPLEX while a client sends, once for each
#           slot
#   part 3  commands the voter refuses: while the group forms; a restart
#           that would leave the group with two for good (-r off), or with
#           fewer than two to agree (DUPLEX); a restart of a slot that has
#           no healthy replica
#   part 4  a slot that was given up: generations 2 to 6 of slot 1 exit at
#           their start. Once with "restart 1" and once with "reset"
#   part 5  SAFE_STOP, then "reset": (a) with a state, two replicas killed;
#           (b) a stateless service, with a client that sends throughout;
#           (c) SAFE_STOP that came from a replica hung inside GET_STATE
#           during a resync; (d) a reset that takes a while, because the
#           new replica of slot 2 is slow to start
#   part 6  a reset that cannot be completed: every new replica of slot 2 exits
#           at its start
#   part 7  "program <slot> <path>": one slot is started from another program
#           (PLAN.md 14.1), to update one replica at a time through the vote.
#           (a) the same program under another path; (b) a build that answers
#           ADD differently; (c) a build whose state has another size;
#           (d) where the command is refused; (e) a reset in SAFE_STOP
#           afterwards
# S24_ONLY=<part>,... runs single parts.
# Passes when
#   - part 1: mode --w-------; reading is refused; five writes that are not
#     commands fail, and the proxy has counted and logged none of them
#   - part 2: the client has every request correct, 0 wrong and 0 errors;
#     the slot's replica is a new process of generation 2, resynced; no
#     fault is counted; all three replicas hold what the client was given
#   - part 3: every such write succeeds as a write, is counted as refused,
#     and changes nothing: the same replicas, the same generations
#   - part 4: the slot is FAILED; the command makes it start again;
#     generation 7 comes up and is given the state; the group is TRIPLEX
#   - part 5: after the reset the group is TRIPLEX with three new processes
#     of new generations and no old one left; a service with state begins
#     from its initial state (total 0), and a fault after that is masked and
#     repaired as always. (b): the client saw no wrong answer, and its
#     errors are exactly the requests the proxy refused. (d): while the
#     reset is going on the group is still in SAFE_STOP and refuses, and a
#     second reset is refused
#   - part 6: the proxy says that the reset failed, stays in SAFE_STOP and
#     goes on refusing; it is still running, a second reset ends the same
#     way, and when it is stopped it leaves nothing behind
#   - part 7: a write that names no slot, a path that is not absolute or a
#     file that is not there fails and reaches nobody. The command itself
#     starts nothing: the same processes go on, and the status device names
#     the program for that slot and for no other. (a): after "restart 1" the
#     slot's replica runs the other file, has the state and votes, the two
#     others still run the command line's program, and so does slot 0 when
#     it is restarted afterwards; a replica of slot 1 that is replaced after
#     a fault runs the other file again. (b): every generation of the new
#     program is voted out at its first ADD, the slot is FAILED after the
#     budget, the client that sent throughout has no wrong answer and no
#     error, and the old program is brought back by "program" and "restart".
#     (c): the new program never takes the state and never votes; the slot
#     is FAILED. (d): refused wherever "restart" of that slot is, and the
#     program of the slot is then unchanged. (e): the three new replicas of
#     a reset are started each from its slot's program
cd "$(dirname "$0")" || exit 2
. ./lib.sh

CTL=/dev/tmr/$SERVICE/ctl

# op <command>: writes one command to the ctl file. Its status is that of the write.
op() {
    echo "$1" 2>/dev/null >"$CTL"
}

# expect_op <command>: the write must succeed
expect_op() {
    if op "$1"; then
        ok "ctl: '$1' was written"
    else
        bad "ctl: the write of '$1' failed"
    fi
}

# expect_no_op <description> <command...>: the write must fail
expect_no_op() {
    eno_desc=$1
    shift
    if "$@" 2>/dev/null >"$CTL"; then
        bad "ctl: $eno_desc was accepted"
    else
        ok "ctl: $eno_desc is refused"
    fi
}

# only <part>: true if that part is to be run
only() {
    [ -z "$S24_ONLY" ] && return 0
    case ",$S24_ONLY," in
    *",$1,"*) return 0 ;;
    esac
    return 1
}

# gens: the three generations, as the status device has them now
gens() {
    echo "$(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen)"
}

# pids: the three pids
pids() {
    echo "$(dstat replica.0.pid) $(dstat replica.1.pid) $(dstat replica.2.pid)"
}

# reset_done: for wait_until: the group serves again and the reset is over
reset_done() {
    rd_pic=$(cat "$STATUS" 2>/dev/null)
    echo "$rd_pic" | grep -q '^mode=TRIPLEX$' && echo "$rd_pic" | grep -q '^reset_in_progress=0$'
}

# expect_new_group <generations before> <pids before>: after a reset every slot has a healthy replica of a
# later generation, and none of the processes that were there before is left
expect_new_group() {
    eng_i=0
    for eng_old in $1; do
        eng_now=$(dstat replica.$eng_i.gen)
        check "slot $eng_i: HEALTHY, generation $eng_now after $eng_old" \
            [ "$(dstat replica.$eng_i.state)" = HEALTHY -a "${eng_now:-0}" -gt "$eng_old" ]
        eng_i=$((eng_i + 1))
    done
    for eng_pid in $2; do
        [ "$eng_pid" -gt 0 ] || continue
        check "the process $eng_pid of the old group is gone" sh -c "! kill -0 $eng_pid"
    done
    expect_svc_count 3 "three counter_svc processes are running"
}

# expect_refused_now: a client that asks now is refused with EIO
expect_refused_now() {
    check "a client is refused with EIO" \
        sh -c "./counter_client -g $SERVICE 2>&1 | grep -q 'cannot read the total: Input/output error'"
}

# kill_two <slot> <slot>: both replicas by one kill command, then SAFE_STOP
kill_two() {
    kill -KILL "$(dstat replica.$1.pid)" "$(dstat replica.$2.pid)"
    wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not reach SAFE_STOP (mode=$(dstat mode))"
}

# expect_end: after stop_proxy: a clean exit, nothing fatal, nothing left
expect_end() {
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    check "the proxy's log has no fatal line" sh -c "! grep -q '^tmr_proxy: fatal' $PLOG"
    wait_until 30 svc_count_is 0
    expect_svc_count 0 "no counter_svc is left"
    check "the ctl file is gone with its proxy" sh -c "! test -e $CTL"
}

kill_leftovers

only 1 && {
echo "== S24 part 1: the file =="
start_proxy s24.proxy.1.log || finish S24
ls -l /dev/tmr/$SERVICE/
check "the ctl file is there, write-only and for its owner (--w-------)" \
    sh -c "ls -l $CTL | grep -q '^--w------- '"
check "the ctl file belongs to root" sh -c "ls -ln $CTL | grep -Eq '^[-w]+ +[0-9]+ +0 '"
check "reading the ctl file is refused" sh -c "! cat $CTL"
expect_no_op "a word that is no command" echo bogus
expect_no_op "restart without a slot" echo restart
expect_no_op "restart of a slot that does not exist" echo "restart 3"
expect_no_op "a command with something after it" echo "reset now"
expect_no_op "two commands in one write" printf 'reset\nreset\n'
expect_no_op "restart with a two-digit slot" echo "restart 12"
expect_no_op "restart with a letter after the slot" echo "restart 1x"
expect_no_op "restart with a word after the slot" echo "restart 0 now"
check "the status file is still read-only" sh -c "! echo reset 2>/dev/null >$STATUS"
expect_dstat ctl_accepted 0
expect_dstat ctl_refused 0
check "none of them reached the voter: the log has no operator line" sh -c "! grep -q '^tmr_proxy: operator' $PLOG"
./counter_client $SERVICE 100 >s24.client.1.log 2>&1
expect_client s24.client.1.log 100
BEFORE="$(gens) $(pids)"
expect_op reset
wait_until 30 dstat_is ctl_accepted 1 || bad "the reset was not taken"
expect_log "a reset with nothing to reset" '^tmr_proxy: operator: reset accepted: mode=TRIPLEX, 0 slot\(s\) were FAILED'
./counter_client $SERVICE 100 >s24.client.1b.log 2>&1
expect_client s24.client.1b.log 100
check "it changed nothing: the same replicas ($BEFORE)" [ "$(gens) $(pids)" = "$BEFORE" ]
expect_dstat mode TRIPLEX
expect_dstat starts 3
expect_dstat group_resets 0
expect_dstat operator_restarts 0
expect_dstat reset_in_progress 0
stop_proxy
proxy_events
expect_end
}

for SLOT in 0 1 2; do
    only 2 || continue
    echo "== S24 part 2: restart $SLOT in TRIPLEX, while a client sends =="
    start_proxy s24.proxy.2.$SLOT.log || finish S24
    ./counter_client -w 2000 $SERVICE 2000 >s24.client.2.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q '^progress 500$' s24.client.2.$SLOT.log || bad "the client did not reach request 500"
    OLD=$(dstat replica.$SLOT.pid)
    expect_op "restart $SLOT"
    wait_client "$CLIENT" 600
    grep -v '^progress' s24.client.2.$SLOT.log
    expect_client s24.client.2.$SLOT.log 2000
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
    expect_replica $SLOT HEALTHY 2
    for S in $(others $SLOT); do
        expect_replica "$S" HEALTHY 1
    done
    check "the replica that was replaced (pid $OLD) is gone" sh -c "! kill -0 $OLD"
    expect_svc_count 3 "three counter_svc processes are running"
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.2.$SLOT.log)"
    cat "$STATUS" >s24.status.2.$SLOT.txt
    stop_proxy
    proxy_events
        expect_snapshot_is_stats s24.status.2.$SLOT.txt
    expect_log "the command was taken" "^tmr_proxy: operator: restart slot=$SLOT accepted\$"
    expect_log "the replica was taken out for it" "^tmr_proxy: operator: slot=$SLOT gen=1 pid=$OLD taken out to be replaced state=FAULTY mode=DUPLEX\$"
    expect_log "the new one was given the state" "^tmr_proxy: resync completed: slot=$SLOT gen=2 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat ctl_accepted 1
    expect_stat ctl_refused 0
    expect_stat operator_restarts 1
    expect_stat group_resets 0
    # Not a fault, and not counted as one.
    expect_stat faults_detected 0
    expect_stat faults_masked 0
    expect_stat suspects 0
    expect_stat starts 4
    expect_stat starts_failed 0
    expect_stat restarts 1
    expect_stat resyncs_completed 1
    expect_stat resyncs_aborted 0
    expect_stat no_majority 0
    expect_stat refused 0
    expect_end
done

only 3 && {
echo "== S24 part 3: commands while the group forms (slot 2 registers its name 1.5 s late) =="
PLOG=s24.proxy.3a.log
./tmr_proxy $SERVICE ./counter_svc -f ".r2.:late:0:1500" >"$PLOG" 2>&1 &
PROXY=$!
wait_until 50 dstat_is mode STARTING || bad "the status device did not show STARTING"
expect_op reset
expect_op "restart 0"
wait_until 20 dstat_is ctl_refused 2 || bad "the two commands were not refused (ctl_refused=$(dstat ctl_refused))"
wait_until 100 test -e /dev/name/local/$SERVICE || bad "the group did not form"
expect_dstat mode TRIPLEX
expect_dstat ctl_accepted 0
expect_dstat ctl_refused 2
expect_dstat starts 3
check "the generations are 1 1 1 ($(gens))" [ "$(gens)" = "1 1 1" ]
./counter_client $SERVICE 100 >s24.client.3a.log 2>&1
expect_client s24.client.3a.log 100
stop_proxy
expect_log_count "refusals that say the group is still forming" '^tmr_proxy: operator: (reset|restart slot=0) refused: the group is still forming \(mode=STARTING\)$' 2
expect_end

echo "== S24 part 3: a restart that would leave the group with two for good (-r off), or with fewer than two =="
start_proxy s24.proxy.3b.log -r off || finish S24
./counter_client $SERVICE 100 >s24.client.3b.log 2>&1
expect_client s24.client.3b.log 100
BEFORE="$(gens) $(pids)"
expect_op "restart 0"
wait_until 20 dstat_is ctl_refused 1 || bad "restart 0 in TRIPLEX under -r off was not refused"
expect_dstat mode TRIPLEX
check "nothing changed: the same replicas ($BEFORE)" [ "$(gens) $(pids)" = "$BEFORE" ]
inject kill 1
wait_until 50 dstat_is mode DUPLEX || bad "the group did not go to DUPLEX"
wait_until 50 dstat_is replica.1.state DOWN
BEFORE="$(gens) $(pids)"
expect_op "restart 0"
expect_op "restart 1"
expect_op reset
wait_until 20 dstat_is ctl_accepted 1 || bad "the reset was not taken"
expect_dstat ctl_refused 3
expect_dstat mode DUPLEX
expect_dstat replica.1.state DOWN
check "nothing changed: the same replicas ($BEFORE)" [ "$(gens) $(pids)" = "$BEFORE" ]
./counter_client $SERVICE 300 >s24.client.3c.log 2>&1
expect_client s24.client.3c.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.3c.log)" "0 2"
stop_proxy
proxy_events
expect_log "refused in TRIPLEX under -r off" '^tmr_proxy: operator: restart slot=0 refused: a replica that is taken out of this group does not come back \(mode=TRIPLEX\)$'
expect_log "refused in DUPLEX" '^tmr_proxy: operator: restart slot=0 refused: fewer than three replicas are healthy.* \(mode=DUPLEX\)$'
expect_log "refused for a slot that is DOWN" '^tmr_proxy: operator: restart slot=1 refused: the slot has no healthy replica to replace \(mode=DUPLEX\)$'
expect_stat operator_restarts 0
expect_stat group_resets 0
expect_stat faults_detected 1
expect_stat starts 3
expect_end
}

for CMD in "restart 1" reset; do
    only 4 || continue
    TAG=$(echo "$CMD" | tr -d ' ')
    echo "== S24 part 4: generations 2 to 6 of slot 1 exit at their start; the slot is FAILED; then '$CMD' =="
    start_proxy s24.proxy.4.$TAG.log -- -f ".r1.g2:exit:0" -f ".r1.g3:exit:0" -f ".r1.g4:exit:0" -f ".r1.g5:exit:0" \
        -f ".r1.g6:exit:0" || finish S24
    ./counter_client $SERVICE 200 >s24.client.4.$TAG.log 2>&1
    expect_client s24.client.4.$TAG.log 200
    wait_until 20 dstat_is replica.1.attempts 0 || bad "slot 1 did not get its budget back from the client's requests"
    inject kill 1
    wait_until 100 dstat_is replica.1.state FAILED || bad "slot 1 was not given up (state=$(dstat replica.1.state))"
    expect_dstat mode DUPLEX
    expect_dstat replica.1.gen 6
    expect_dstat starts_failed 5
    expect_dstat replicas_failed 1
    expect_op "restart 0"
    wait_until 20 dstat_is ctl_refused 1 || bad "restart 0 with two healthy replicas was not refused"
    expect_dstat replica.1.state FAILED
    expect_op "$CMD"
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
    expect_replica 1 HEALTHY 7
    expect_replica 0 HEALTHY 1
    expect_replica 2 HEALTHY 1
    ./counter_client $SERVICE 300 >s24.client.4b.$TAG.log 2>&1
    expect_client s24.client.4b.$TAG.log 300
    expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.4b.$TAG.log)"
    expect_dstat replica.1.attempts 0
    stop_proxy
    proxy_events
        expect_log "the slot may be started again" '^tmr_proxy: operator: slot=1 was FAILED and may be started again state=DOWN$'
    expect_log "generation 7 was given the state" '^tmr_proxy: resync completed: slot=1 gen=7 .*state=HEALTHY mode=TRIPLEX$'
    expect_stat mode TRIPLEX
    expect_stat ctl_accepted 1
    expect_stat ctl_refused 1
    expect_stat operator_restarts 0
    expect_stat group_resets 0
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat starts 9
    expect_stat starts_failed 5
    expect_stat replicas_failed 1
    expect_stat restarts 1
    expect_stat resyncs_completed 1
    expect_stat refused 0
    expect_end
done

only 5 && {
echo "== S24 part 5a: two replicas killed, SAFE_STOP, reset =="
start_proxy s24.proxy.5a.log || finish S24
./counter_client $SERVICE 200 >s24.client.5a.log 2>&1
expect_client s24.client.5a.log 200
kill_two 0 2
expect_refused_now
expect_op "restart 1"
wait_until 20 dstat_is ctl_refused 1 || bad "restart 1 in SAFE_STOP was not refused"
expect_dstat mode SAFE_STOP
# Whatever was started for slot 0 between the two deaths has been stopped by now.
wait_until 30 svc_count_is 1
G0=$(gens)
P0=$(pids)
STARTS0=$(dstat starts)
REFUSED0=$(dstat refused)
LEFT=$(dstat replica.1.pid)
expect_op reset
wait_until 100 reset_done || bad "the reset was not completed (mode=$(dstat mode) reset_in_progress=$(dstat reset_in_progress))"
expect_dstat mode TRIPLEX
expect_new_group "$G0" "$P0"
check "the replica that was left (pid $LEFT) was stopped" sh -c "! kill -0 $LEFT"
expect_dstat starts $((STARTS0 + 3))
expect_dstat group_resets 1
expect_dstat state_contract yes
check "the service begins from its initial state: the group's total is 0" \
    [ "$(./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p')" = 0 ]
./counter_client $SERVICE 300 >s24.client.5a2.log 2>&1
expect_client s24.client.5a2.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.5a2.log)"
expect_dstat refused "$REFUSED0"
# The new group is a group like any other: a fault is masked and repaired.
RESTARTS0=$(dstat restarts)
MASKED0=$(dstat faults_masked)
G1=$(dstat replica.0.gen)
inject kill 0
wait_until 100 dstat_is replica.0.gen $((G1 + 1))
wait_until 100 dstat_is mode TRIPLEX || bad "the new group did not repair a fault (mode=$(dstat mode))"
expect_dstat restarts $((RESTARTS0 + 1))
expect_dstat faults_masked $((MASKED0 + 1))
./counter_client $SERVICE 100 >s24.client.5a3.log 2>&1
expect_client s24.client.5a3.log 100
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.5a3.log)"
cat "$STATUS" >s24.status.5a.txt
stop_proxy
proxy_events
expect_snapshot_is_stats s24.status.5a.txt
expect_log "refused in SAFE_STOP" '^tmr_proxy: operator: restart slot=1 refused: the group is in SAFE_STOP; only a reset ends that \(mode=SAFE_STOP\)$'
expect_log "the reset was taken" '^tmr_proxy: operator: reset accepted: the group is in SAFE_STOP and is formed anew'
expect_log "the replica that was left was stopped" "^tmr_proxy: operator: reset: slot=1 gen=1 pid=$LEFT stopped, and its state given up state=FAULTY\$"
expect_log "the reset was completed" '^tmr_proxy: operator: reset completed: three new replicas, generations [0-9]+ [0-9]+ [0-9]+, mode=TRIPLEX'
expect_stat mode TRIPLEX
expect_stat ctl_accepted 1
expect_stat ctl_refused 1
expect_stat operator_restarts 0
expect_stat group_resets 1
expect_stat faults_detected 3
expect_stat faults_masked 2
expect_stat replicas_failed 0
expect_end

echo "== S24 part 5b: a stateless service, a client that sends through SAFE_STOP and the reset =="
start_proxy s24.proxy.5b.log -r stateless || finish S24
./counter_client -x -w 2000 $SERVICE 0 >s24.client.5b.log 2>&1 &
CLIENT=$!
wait_until 100 progress_past s24.client.5b.log 200 || bad "the client did not get going"
G0=$(gens)
kill_two 0 1
REFUSED0=$(dstat refused)
wait_until 100 sh -c "[ \$(sed -n 's/^refused=//p' $STATUS) -gt $((REFUSED0 + 50)) ]" || bad "the client's requests were not being refused"
VOTED0=$(dstat voted)
check "nothing is answered in SAFE_STOP (voted $VOTED0, then $(dstat voted))" [ "$(dstat voted)" = "$VOTED0" ]
expect_op reset
wait_until 100 reset_done || bad "the reset was not completed (mode=$(dstat mode))"
wait_until 100 sh -c "[ \$(sed -n 's/^voted=//p' $STATUS) -gt $((VOTED0 + 300)) ]" || bad "the client was not answered again after the reset"
kill -TERM "$CLIENT"
wait_client "$CLIENT" 100
grep -v '^progress' s24.client.5b.log
client_counts s24.client.5b.log
check "client: 0 wrong (requests=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" [ "$C_WRONG" -eq 0 ]
check "client: every request was answered correctly or refused" [ $((C_CORRECT + C_ERRORS)) -eq "$C_SENT" ]
check "client: it was refused for a while, and answered before and after" [ "$C_ERRORS" -gt 50 -a "$C_CORRECT" -gt 500 ]
check "client: its errors ($C_ERRORS) are the requests the proxy refused ($(dstat refused)) or could not decide ($(dstat no_majority))" \
    [ "$C_ERRORS" -eq $(($(dstat refused) + $(dstat no_majority))) ]
expect_dstat mode TRIPLEX
I=0
for OLD in $G0; do
    check "slot $I: HEALTHY, generation $(dstat replica.$I.gen) after $OLD" \
        [ "$(dstat replica.$I.state)" = HEALTHY -a "$(dstat replica.$I.gen)" -gt "$OLD" ]
    I=$((I + 1))
done
expect_svc_count 3 "three counter_svc processes are running"
expect_dstat state_contract not_asked
stop_proxy
proxy_events
expect_stat mode TRIPLEX
expect_stat group_resets 1
expect_stat ctl_accepted 1
expect_stat ctl_refused 0
expect_end

echo "== S24 part 5c: SAFE_STOP from a replica hung inside GET_STATE during a resync, then reset =="
start_proxy s24.proxy.5c.log -R 300 -- -f ".r2.g1:hangget:1" || finish S24
./counter_client $SERVICE 200 >s24.client.5c.log 2>&1
expect_client s24.client.5c.log 200
inject kill 0
wait_until 100 dstat_is mode SAFE_STOP || bad "the group did not reach SAFE_STOP (mode=$(dstat mode))"
expect_dstat detect_timeout 1
expect_dstat resyncs_aborted 1
expect_refused_now
wait_until 30 svc_count_is 1
G0=$(gens)
P0=$(pids)
expect_op reset
wait_until 100 reset_done || bad "the reset was not completed (mode=$(dstat mode) reset_in_progress=$(dstat reset_in_progress))"
expect_new_group "$G0" "$P0"
expect_dstat resync_step idle
./counter_client $SERVICE 300 >s24.client.5c2.log 2>&1
expect_client s24.client.5c2.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.5c2.log)"
RESYNCS0=$(dstat resyncs_completed)
inject kill 1
wait_until 100 sh -c "[ \$(sed -n 's/^resyncs_completed=//p' $STATUS) -eq $((RESYNCS0 + 1)) ]" || bad "the new group did not resync a replica"
wait_until 50 dstat_is mode TRIPLEX
expect_dstat mode TRIPLEX
./counter_client $SERVICE 100 >s24.client.5c3.log 2>&1
expect_client s24.client.5c3.log 100
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.5c3.log)"
stop_proxy
proxy_events
expect_stat mode TRIPLEX
expect_stat group_resets 1
expect_end

echo "== S24 part 5d: a reset that takes a while (the new replica of slot 2 registers its name 1.5 s late) =="
start_proxy s24.proxy.5d.log -- -f ".r2.:late:1:1500" || finish S24
./counter_client $SERVICE 200 >s24.client.5d.log 2>&1
expect_client s24.client.5d.log 200
kill_two 0 1
wait_until 30 svc_count_is 1
G0=$(gens)
P0=$(pids)
expect_op reset
wait_until 20 dstat_is reset_in_progress 1 || bad "the status device did not show the reset going on"
PIC=$(cat "$STATUS")
echo "$PIC" | grep -E '^(mode|reset_in_progress|replica\.[0-2]\.(state|gen))=' | tr '\n' ' '
echo
check "while the reset is going on the group is still in SAFE_STOP" sh -c "echo '$PIC' | grep -q '^mode=SAFE_STOP\$'"
check "and slot 2 is being started" sh -c "echo '$PIC' | grep -Eq '^replica\.2\.state=(FAULTY|DOWN|RESTARTING)\$'"
expect_refused_now
expect_op reset
expect_op "restart 0"
wait_until 20 dstat_is ctl_refused 2 || bad "a second reset and a restart were not refused during the reset (ctl_refused=$(dstat ctl_refused))"
check "the reset was still going on then (reset_in_progress=$(dstat reset_in_progress) mode=$(dstat mode))" \
    grep -q '^tmr_proxy: operator: reset refused: a reset is going on (mode=SAFE_STOP)$' "$PLOG"
wait_until 100 reset_done || bad "the reset was not completed (mode=$(dstat mode) reset_in_progress=$(dstat reset_in_progress))"
expect_new_group "$G0" "$P0"
./counter_client $SERVICE 300 >s24.client.5d2.log 2>&1
expect_client s24.client.5d2.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.5d2.log)"
stop_proxy
proxy_events
expect_stat mode TRIPLEX
expect_stat group_resets 1
expect_stat ctl_accepted 1
expect_stat ctl_refused 2
expect_end
}

only 6 && {
echo "== S24 part 6: a reset that cannot be completed: every new replica of slot 2 exits at its start (budget 2) =="
start_proxy s24.proxy.6.log -n 2 -- -f ".r2.:exit:1" || finish S24
./counter_client $SERVICE 200 >s24.client.6.log 2>&1
expect_client s24.client.6.log 200
kill_two 0 1
wait_until 30 svc_count_is 1
for ROUND in 1 2; do
    G0="$(dstat replica.0.gen) $(dstat replica.1.gen)"
    expect_op reset
    wait_until 100 sh -c "[ \$(grep -c '^tmr_proxy: operator: reset failed' $PLOG) -eq $ROUND ]" || bad "reset $ROUND: the proxy did not say that the reset failed"
    wait_until 30 dstat_is reset_in_progress 0
    expect_dstat reset_in_progress 0
    expect_dstat mode SAFE_STOP
    expect_dstat replica.2.state FAILED
    expect_dstat group_resets $ROUND
    check "reset $ROUND: slots 0 and 1 were started anew (generations $G0, then $(dstat replica.0.gen) $(dstat replica.1.gen))" \
        [ "$(dstat replica.0.gen)" -gt "${G0% *}" -a "$(dstat replica.1.gen)" -gt "${G0#* }" ]
    expect_refused_now
    check "reset $ROUND: the proxy is still running" kill -0 "$PROXY"
done
stop_proxy
proxy_events
expect_log_count "the proxy said twice that the reset failed" '^tmr_proxy: operator: reset failed: slot=2 did not start in 2 attempts; the group stays in SAFE_STOP$' 2
expect_stat mode SAFE_STOP
expect_stat group_resets 2
expect_stat ctl_accepted 2
expect_stat replicas_failed 2
expect_end
}
# The other programs of part 7, each in a directory of its own under the name counter_svc, so that the
# library's count of counter_svc processes and its clean-up see them like any replica.
#   v_same    the program of the command line, as another file
#   v_answer  a build that answers every ADD with one bit of the total flipped; its state is the same
#   v_state   a build whose state is eight bytes longer
make_variants() {
    for mv_v in same answer state; do
        mkdir -p v_$mv_v
    done
    cp ./counter_svc v_same/counter_svc
    cp ./counter_svc_v_answer v_answer/counter_svc 2>/dev/null || bad "counter_svc_v_answer is not here"
    cp ./counter_svc_v_state v_state/counter_svc 2>/dev/null || bad "counter_svc_v_state is not here"
}

# slot_exe <slot>: the file the slot's process runs, as /proc/<pid>/exefile gives it
slot_exe() {
    se_x=
    se_pid=$(dstat "replica.$1.pid")
    [ "${se_pid:-0}" -gt 0 ] && read -r se_x 2>/dev/null <"/proc/$se_pid/exefile"
    echo "$se_x"
}

# expect_slot_runs <slot> <same|answer|state|line>: which file the slot's process runs; "line" is the
# program of the proxy's command line
expect_slot_runs() {
    esr_x=$(slot_exe "$1")
    case "$2:$esr_x" in
    line:*/v_*/counter_svc) bad "slot $1 runs $esr_x, not the program of the command line" ;;
    line:*/counter_svc) ok "slot $1 runs the program of the command line ($esr_x)" ;;
    "$2":*/v_"$2"/counter_svc) ok "slot $1 runs the other program ($esr_x)" ;;
    *) bad "slot $1 runs '$esr_x', expected $2" ;;
    esac
}

# program_key <slot>: the program the status device names for the slot; empty if it names none
program_key() {
    dstat "replica.$1.program"
}

only 7 && {
make_variants
V=$PWD
echo "== S24 part 7a: slot 1 from the same program under another path, while a client sends =="
start_proxy s24.proxy.7a.log || finish S24
./counter_client -w 2000 $SERVICE 2000 >s24.client.7a.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 300$' s24.client.7a.log || bad "the client did not reach request 300"
expect_no_op "program without a slot" echo program
expect_no_op "program without a path" echo "program 1"
expect_no_op "program for a slot that does not exist" echo "program 3 $V/v_same/counter_svc"
expect_no_op "a path that is not absolute" echo "program 1 v_same/counter_svc"
expect_no_op "a file that is not there" echo "program 1 $V/v_same/no_such_program"
expect_no_op "a directory" echo "program 1 $V/v_same"
cp ./counter_svc v_same/notexec && chmod 644 v_same/notexec || bad "could not make the non-executable file"
expect_no_op "a readable file that cannot be run (mode 0644)" echo "program 1 $V/v_same/notexec"
expect_no_op "a path of 300 characters" echo "program 1 /$(printf '%0300d' 0)"
expect_dstat ctl_accepted 0
expect_dstat ctl_refused 0
check "none of them reached the voter: the log has no operator line" sh -c "! grep -q '^tmr_proxy: operator' $PLOG"
BEFORE="$(gens) $(pids)"
expect_op "program 1 $V/v_same/counter_svc"
wait_until 30 dstat_is ctl_accepted 1 || bad "the command was not taken (ctl_accepted=$(dstat ctl_accepted) ctl_refused=$(dstat ctl_refused))"
expect_log "the command was taken" "^tmr_proxy: operator: program slot=1 accepted: its next generation is started from $V/v_same/counter_svc\$"
check "the command started nothing: the same replicas ($BEFORE)" [ "$(gens) $(pids)" = "$BEFORE" ]
check "the status device names the program for slot 1 ($(program_key 1))" [ "$(program_key 1)" = "$V/v_same/counter_svc" ]
check "and for no other slot" [ -z "$(program_key 0)$(program_key 2)" ]
expect_slot_runs 1 line
OLD=$(dstat replica.1.pid)
expect_op "restart 1"
wait_until 100 dstat_is replica.1.gen 2 || bad "slot 1 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
expect_replica 1 HEALTHY 2
expect_slot_runs 1 same
expect_slot_runs 0 line
expect_slot_runs 2 line
check "the replica that was replaced (pid $OLD) is gone" sh -c "! kill -0 $OLD"
wait_client "$CLIENT" 600
grep -v '^progress' s24.client.7a.log
expect_client s24.client.7a.log 2000
expect_totals "$(client_acked s24.client.7a.log)"
A0=$(dstat replica.0.agreed); A1=$(dstat replica.1.agreed); A2=$(dstat replica.2.agreed)
./counter_client $SERVICE 300 >s24.client.7a2.log 2>&1
expect_client s24.client.7a2.log 300
check "during a second client of 300 requests each slot agreed 302 times more: the new program votes with the two others" \
    [ "$(($(dstat replica.0.agreed) - A0)) $(($(dstat replica.1.agreed) - A1)) $(($(dstat replica.2.agreed) - A2))" = "302 302 302" ]
echo "-- only that slot: restart 0 --"
expect_op "restart 0"
wait_until 100 dstat_is replica.0.gen 2 || bad "slot 0 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
expect_replica 0 HEALTHY 2
expect_slot_runs 0 line
check "the status device still names a program for slot 1 alone" \
    [ "$(program_key 1)" = "$V/v_same/counter_svc" -a -z "$(program_key 0)$(program_key 2)" ]
echo "-- the program stays the slot's: slot 1 is killed --"
inject kill 1
wait_until 100 dstat_is replica.1.gen 3 || bad "slot 1 was not started again after the kill"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
expect_replica 1 HEALTHY 3
expect_slot_runs 1 same
./counter_client $SERVICE 300 >s24.client.7a3.log 2>&1
expect_client s24.client.7a3.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.7a3.log)"
expect_svc_count 3 "three counter_svc processes are running"
stop_proxy
proxy_events
expect_log "the start of generation 2 names the program" "^tmr_proxy: starting: slot=1 gen=2 .*state=RESTARTING program=$V/v_same/counter_svc\$"
check "no other slot's start names a program" sh -c "! grep -q '^tmr_proxy: starting: slot=[02] .*program=' $PLOG"
expect_stat mode TRIPLEX
expect_stat ctl_accepted 3
expect_stat ctl_refused 0
expect_stat operator_restarts 2
expect_stat faults_detected 1
expect_stat faults_masked 1
expect_stat starts 6
expect_stat starts_failed 0
expect_stat resyncs_completed 3
expect_stat resyncs_aborted 0
expect_stat no_majority 0
expect_stat refused 0
expect_end

echo "== S24 part 7b: slot 1 from a program that answers ADD differently, while a client sends; then back =="
start_proxy s24.proxy.7b.log || finish S24
./counter_client -w 2000 $SERVICE 0 >s24.client.7b.log 2>&1 &
CLIENT=$!
wait_until 600 grep -q '^progress 300$' s24.client.7b.log || bad "the client did not reach request 300"
expect_op "program 1 $V/v_answer/counter_svc"
wait_until 30 dstat_is ctl_accepted 1 || bad "the command was not taken"
expect_op "restart 1"
wait_until 300 dstat_is replica.1.state FAILED || bad "slot 1 was not given up (state=$(dstat replica.1.state) gen=$(dstat replica.1.gen))"
expect_dstat mode DUPLEX
expect_dstat replica.1.gen 6
expect_dstat replicas_failed 1
expect_slot_gone 1
expect_svc_count 2 "two counter_svc processes are running"
kill -TERM "$CLIENT"
wait_client "$CLIENT" 100
grep -v '^progress' s24.client.7b.log
expect_client_clean s24.client.7b.log
expect_totals "$(client_acked s24.client.7b.log)" "0 2"
echo "-- back to the old program --"
expect_op "program 1 $V/counter_svc"
expect_op "restart 1"
wait_until 100 dstat_is replica.1.gen 7 || bad "slot 1 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX (mode=$(dstat mode))"
expect_replica 1 HEALTHY 7
expect_slot_runs 1 line
./counter_client $SERVICE 300 >s24.client.7b2.log 2>&1
expect_client s24.client.7b2.log 300
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.7b2.log)"
stop_proxy
proxy_events
expect_log_count "generations of the new program that were given the state and promoted" \
    '^tmr_proxy: resync completed: slot=1 gen=[2-6] .*state=HEALTHY mode=TRIPLEX$' 5
expect_log_count "and voted out at an answer" '^tmr_proxy: fault: slot=1 gen=[2-6] .*kind=mismatch' 5
check "each said which program it is" [ "$(grep -c '^counter_svc: counter\.r1\.g[2-6] is the build that answers ADD differently' $PLOG)" -eq 5 ]
expect_stat mode TRIPLEX
expect_stat ctl_accepted 4
expect_stat ctl_refused 0
expect_stat operator_restarts 1
expect_stat faults_detected 5
expect_stat faults_masked 5
expect_stat detect_mismatch 5
expect_stat replicas_failed 1
expect_stat no_majority 0
expect_stat refused 0
expect_end

echo "== S24 part 7c: slot 2 from a program whose state has another size =="
start_proxy s24.proxy.7c.log || finish S24
./counter_client $SERVICE 100 >s24.client.7c.log 2>&1
expect_client s24.client.7c.log 100
wait_until 20 dstat_is replica.2.attempts 0 || bad "slot 2 did not get its budget back from the client's requests"
A2=$(dstat replica.2.agreed)
expect_op "program 2 $V/v_state/counter_svc"
expect_op "restart 2"
wait_until 300 dstat_is replica.2.state FAILED || bad "slot 2 was not given up (state=$(dstat replica.2.state) gen=$(dstat replica.2.gen))"
expect_dstat mode DUPLEX
expect_dstat replica.2.gen 6
expect_dstat resyncs_aborted 5
expect_dstat resyncs_completed 0
expect_slot_gone 2
./counter_client $SERVICE 300 >s24.client.7c2.log 2>&1
expect_client s24.client.7c2.log 300
check "the new program never voted: slot 2 agreed with nothing since (agreed $(dstat replica.2.agreed), was $A2)" \
    [ "$(dstat replica.2.agreed)" = "$A2" ]
expect_totals "$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s24.client.7c2.log)" "0 1"
stop_proxy
proxy_events
expect_log_count "resyncs given up because the new program refused the state" \
    '^tmr_proxy: resync aborted: slot=2 gen=[2-6] step=install kind=set_state_error' 5
expect_stat mode DUPLEX
expect_stat operator_restarts 1
expect_stat faults_detected 0
expect_stat detect_mismatch 0
expect_stat starts_failed 5
expect_stat replicas_failed 1
expect_stat restarts 0
expect_stat no_majority 0
expect_stat refused 0
expect_end

echo "== S24 part 7d: where the command is refused: while the group forms (slot 2 registers its name 1.5 s late) =="
PLOG=s24.proxy.7d1.log
./tmr_proxy $SERVICE ./counter_svc -f ".r2.:late:0:1500" >"$PLOG" 2>&1 &
PROXY=$!
wait_until 50 dstat_is mode STARTING || bad "the status device did not show STARTING"
expect_op "program 0 $V/v_same/counter_svc"
wait_until 20 dstat_is ctl_refused 1 || bad "the command was not refused (ctl_refused=$(dstat ctl_refused))"
wait_until 100 test -e /dev/name/local/$SERVICE || bad "the group did not form"
expect_dstat mode TRIPLEX
check "the status device names no program" [ -z "$(program_key 0)$(program_key 1)$(program_key 2)" ]
expect_op "restart 0"
wait_until 100 dstat_is replica.0.gen 2 || bad "slot 0 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
expect_slot_runs 0 line
stop_proxy
expect_log "refused while the group forms" '^tmr_proxy: operator: program slot=0 refused: the group is still forming \(mode=STARTING\)$'
expect_stat ctl_refused 1
expect_end

echo "== S24 part 7d: refused under -r off, in DUPLEX, for a slot that is DOWN, and in SAFE_STOP =="
start_proxy s24.proxy.7d2.log -r off || finish S24
./counter_client $SERVICE 100 >s24.client.7d.log 2>&1
expect_client s24.client.7d.log 100
expect_op "program 0 $V/v_same/counter_svc"
wait_until 20 dstat_is ctl_refused 1 || bad "program 0 in TRIPLEX under -r off was not refused"
inject kill 1
wait_until 50 dstat_is mode DUPLEX || bad "the group did not go to DUPLEX"
wait_until 50 dstat_is replica.1.state DOWN
expect_op "program 0 $V/v_same/counter_svc"
expect_op "program 1 $V/v_same/counter_svc"
wait_until 20 dstat_is ctl_refused 3 || bad "the two commands in DUPLEX were not refused (ctl_refused=$(dstat ctl_refused))"
inject kill 2
wait_until 50 dstat_is mode SAFE_STOP || bad "the group did not reach SAFE_STOP"
expect_op "program 0 $V/v_same/counter_svc"
wait_until 20 dstat_is ctl_refused 4 || bad "the command in SAFE_STOP was not refused"
expect_dstat ctl_accepted 0
check "the status device names no program" [ -z "$(program_key 0)$(program_key 1)$(program_key 2)" ]
stop_proxy
proxy_events
expect_log "refused in TRIPLEX under -r off" '^tmr_proxy: operator: program slot=0 refused: a replica that is taken out of this group does not come back \(mode=TRIPLEX\)$'
expect_log "refused in DUPLEX" '^tmr_proxy: operator: program slot=0 refused: fewer than three replicas are healthy.* \(mode=DUPLEX\)$'
expect_log "refused for a slot that is DOWN" '^tmr_proxy: operator: program slot=1 refused: the slot has no healthy replica to replace \(mode=DUPLEX\)$'
expect_log "refused in SAFE_STOP" '^tmr_proxy: operator: program slot=0 refused: the group is in SAFE_STOP; only a reset ends that \(mode=SAFE_STOP\)$'
expect_end

echo "== S24 part 7d: refused in DUPLEX under the defaults, and the slot's next replica is then of the old program =="
# Slot 2's replacement registers its name 1.5 s late, so the group is DUPLEX for that long with slot 0 HEALTHY.
start_proxy s24.proxy.7d3.log -- -f ".r2.g2:late:0:1500" || finish S24
./counter_client $SERVICE 100 >s24.client.7d3.log 2>&1
expect_client s24.client.7d3.log 100
inject kill 2
wait_until 50 dstat_is mode DUPLEX || bad "the group did not go to DUPLEX"
expect_op "program 0 $V/v_same/counter_svc"
wait_until 20 dstat_is ctl_refused 1 || bad "program 0 in DUPLEX was not refused (ctl_refused=$(dstat ctl_refused) ctl_accepted=$(dstat ctl_accepted))"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
check "the status device names no program" [ -z "$(program_key 0)$(program_key 1)$(program_key 2)" ]
expect_op "restart 0"
wait_until 100 dstat_is replica.0.gen 2 || bad "slot 0 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
expect_slot_runs 0 line
stop_proxy
expect_stat ctl_refused 1
expect_stat ctl_accepted 1
expect_end

echo "== S24 part 7e: slot 1 runs another program; two replicas are killed; reset =="
start_proxy s24.proxy.7e.log || finish S24
./counter_client $SERVICE 100 >s24.client.7e.log 2>&1
expect_client s24.client.7e.log 100
expect_op "program 1 $V/v_same/counter_svc"
expect_op "restart 1"
wait_until 100 dstat_is replica.1.gen 2 || bad "slot 1 was not started again"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
GENS=$(gens)
PIDS=$(pids)
kill_two 0 1
expect_op reset
wait_until 100 reset_done || bad "the reset did not complete (mode=$(dstat mode))"
expect_new_group "$GENS" "$PIDS"
expect_slot_runs 0 line
expect_slot_runs 1 same
expect_slot_runs 2 line
./counter_client $SERVICE 300 >s24.client.7e2.log 2>&1
expect_client s24.client.7e2.log 300
stop_proxy
expect_stat group_resets 1
expect_end
}
finish S24
