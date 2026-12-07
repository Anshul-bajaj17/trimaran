#!/bin/sh
# S14: a fault at each step of the resync (PLAN.md section 3.1). Added in
# stage 4.
#
# A replica is killed while a client runs; its replacement, generation 2, is
# being brought up to date when something goes wrong. Whatever goes wrong,
# and at whichever step, the resync must be given up cleanly: the new
# replica is killed, the two others go on answering as a pair, no client
# sees a wrong answer or an error, and the next generation is resynced from
# the start.
#
# Part 1, one fault per step, sent from outside. A test option of the
# service makes the step last long enough to be seen: the script waits until
# the status device shows the resync of generation 2 at that step, and only
# then kills the new replica with SIGKILL. The proxy's log must name the
# same step as the one the resync was given up in.
#   drain     a slow request is in flight when the new replica connects, so
#             the proxy is waiting for it to finish (R4)
#   snapshot  the two healthy replicas are slow to give their state (R5)
#   install   the new replica is slow to take the state (R6, SET_STATE)
#   verify    the new replica is slow to give the state back; this is the
#             last thing before it is promoted (R6, GET_STATE, before R7)
# The status device and the log are both the proxy's word about itself. So
# before the kill is sent the script also wants to see the step from the
# other side: the replica's own line that it is inside GET_STATE or
# SET_STATE, or, for the drain, pidin showing the slow request's client
# REPLY-blocked on the proxy. And the reason the proxy gives must fit: at
# install and at verify the new replica was inside a control message, so the
# test expects the proxy to report a send error for it; at drain and at
# snapshot it owed nothing, so the test expects kind=died.
# Then a drain with no fault at all, which outlasts the resync deadline
# (-d above -R): the open request is nobody's fault, nobody is given up,
# and the copy that follows has the whole of the deadline.
#
# Part 2, the faults a replica can produce itself at a step, by a test
# option, in generation 2 only. One of the two healthy replicas gives a
# wrong snapshot once, or a state that is right as far as the other's goes
# and one byte longer; each of these once for the replica whose state would
# be installed and once for the other. The new replica refuses the state,
# dies while taking it, hangs while taking it, keeps a wrong state, keeps
# the right state with a byte added, dies or hangs while giving it back.
#
# Part 3, a fault that every new generation meets: the slot ends FAILED when
# its restart budget is used up, and the group stays a pair. Once because
# every new generation refuses the state, and once because the two healthy
# replicas never give the same state: every such resync is counted, on the
# status device and in slog2, and the pair goes on (PLAN 6.3, question 2).
#
# Part 4, an answer that announces a state and carries none. The proxy must
# not take what its buffer held before for the state.
#
# Part 5, the smallest state there is: 0 bytes. A service that links the
# library and keeps nothing gives and takes an empty state, and its replica
# comes back through the same four steps.
#
# In every case a client sends ADD requests the whole time and keeps to its
# own field of the total, so a request that was lost or applied twice shows
# in its next reply. Passes when, in every case,
#   - the client: every request correct, 0 wrong, 0 errors
#   - the resync was given up at the step in question, and for the reason
#   - parts 1, 2, 4 and 5: the replica was resynced, at the next try where
#     one was given up, and the group is TRIPLEX; part 3: the slot is FAILED
#     and the group DUPLEX
#   - the group's total and the total each replica holds equal what the
#     client had acknowledged
cd "$(dirname "$0")" || exit 2
. ./lib.sh

CASE=0

# wanted <tag>: S14_ONLY=<tag>,<tag>... runs only those cases; without it every case is wanted. The
# mutation test (scripts/run_mutation_tests.sh) aims single cases at single defects.
wanted() {
    case ",${S14_ONLY:-$1}," in
    *",$1,"*) return 0 ;;
    esac
    return 1
}

# begin_case <tag> <title> <slot> [proxy options...] [-- service options...]
# Starts the proxy and the client, and kills the replica in <slot> once the client is under way.
begin_case() {
    wanted "$1" || return 1
    TAG=$1
    SLOT=$3
    CASE=$((CASE + 1))
    echo "== S14 case $CASE: $2 (slot $SLOT) =="
    shift 3
    start_proxy "s14.$TAG.proxy.log" "$@" || return 1
    CLOG=s14.$TAG.client.log
    ./counter_client -w 1000 -u 0:24 $SERVICE 0 >"$CLOG" 2>&1 &
    BG=$!
    wait_until 100 grep -q '^progress 200$' "$CLOG" || bad "the client did not get under way"
    inject kill "$SLOT"
    return 0
}

# end_case <step> <kind pattern> <snapshot mismatches>
# Waits for the resync of the next generation, lets the client go on for a while, stops it and checks.
end_case() {
    if ! wait_until 300 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 1 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]"; then
        bad "no resync was completed afterwards (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted))"
    fi
    ec_p=$(progress_of "$CLOG")
    wait_until 100 progress_past "$CLOG" $((ec_p + 200)) || bad "the client did not go on after the resync"
    kill -TERM "$BG"
    wait_client "$BG" 100
    expect_client_clean "$CLOG"
    expect_totals "$(client_acked "$CLOG")"
    expect_replica "$SLOT" HEALTHY 3
    expect_dstat mode TRIPLEX
    stop_proxy
    proxy_events
    expect_log "the resync of generation 2 was given up at step $1" \
        "^tmr_proxy: resync aborted: slot=$SLOT gen=2 step=$1 kind=($2) mode=DUPLEX\$"
    expect_log "the resync of generation 3 was completed" \
        "^tmr_proxy: resync completed: slot=$SLOT gen=3 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat resyncs_started 2
    expect_stat resyncs_aborted 1
    expect_stat resyncs_completed 1
    expect_stat snapshot_mismatch "$3"
    expect_stat starts_failed 1
    expect_stat restarts 1
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat no_majority 0
    expect_stat refused 0
    expect_stat replicas_failed 0
}

# kill_at <step> napper <pid>
# kill_at <step> line <extended regular expression>...
# Waits until the status device shows the resync of generation 2 at that step, and until the step shows
# from the other side as well; then kills the new replica.
#   napper  the client of the slow request is REPLY-blocked on the proxy: the request is open
#   line    each of these lines, which a replica prints when it is inside GET_STATE or SET_STATE, is there
kill_at() {
    ka_step=$1
    shift
    if ! wait_until 100 resync_at "$ka_step" "$SLOT" 2; then
        bad "the status device never showed the resync of generation 2 at step $ka_step (resync_step=$(dstat resync_step))"
        return
    fi
    ka_pid=$RA_PID
    if [ "$1" = napper ]; then
        if wait_until 30 reply_blocked "$2"; then
            ok "step $ka_step: the slow request is open: pidin shows its client waiting on the proxy"
        else
            bad "step $ka_step: pidin did not show the client of the slow request (pid $2) waiting on the proxy"
        fi
    else
        shift
        for ka_re in "$@"; do
            if wait_until 30 grep -E -q "$ka_re" "$PLOG"; then
                ok "step $ka_step: the replica says so itself: $(grep -E "$ka_re" "$PLOG" | head -1)"
            else
                bad "step $ka_step: no line of a replica matches '$ka_re'"
            fi
        done
    fi
    if resync_at "$ka_step" "$SLOT" 2 && [ "$RA_PID" = "$ka_pid" ]; then
        kill -KILL "$ka_pid"
        echo "-- status device: resync_step=$ka_step resync_slot=$SLOT, generation 2 is pid $ka_pid: SIGKILL sent"
    else
        bad "the resync of generation 2 had left step $ka_step before the kill was sent (resync_step=$(dstat resync_step))"
    fi
}

# end_clean: for a case in which nothing may be given up. Waits for the resync of generation 2, lets the
# client go on for a while, stops it and checks.
end_clean() {
    if ! wait_until 300 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 1 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]"; then
        bad "the resync was not completed (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted) slot $SLOT: $(dstat replica.$SLOT.state) gen=$(dstat replica.$SLOT.gen))"
    fi
    ec_p=$(progress_of "$CLOG")
    wait_until 100 progress_past "$CLOG" $((ec_p + 200)) || bad "the client did not go on after the resync"
    kill -TERM "$BG"
    wait_client "$BG" 100
    expect_client_clean "$CLOG"
    expect_totals "$(client_acked "$CLOG")"
    expect_replica "$SLOT" HEALTHY 2
    expect_dstat mode TRIPLEX
    stop_proxy
    proxy_events
    expect_log "the resync of generation 2 was completed" \
        "^tmr_proxy: resync completed: slot=$SLOT gen=2 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat resyncs_started 1
    expect_stat resyncs_aborted 0
    expect_stat resyncs_completed 1
    expect_stat snapshot_mismatch 0
    expect_stat starts_failed 0
    expect_stat restarts 1
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat no_majority 0
    expect_stat refused 0
    expect_stat replicas_failed 0
}

DIED='died|[a-z_]*send_error\([^)]*\)'
GONE='No such process'

kill_leftovers

echo "=== S14 part 1: the new replica is killed at each step ==="

# drain: generation 2 registers its name a second late; by then a request that takes three seconds is in flight.
begin_case drain "killed while the proxy waits for the open request (R4)" 0 -d 6000 -R 20000 -- \
    -f ".r0.g2:late:0:1000" && {
    ./counter_client -N 3000 $SERVICE >s14.drain.nap.log 2>&1 &
    NAPPER=$!
    kill_at drain napper "$NAPPER"
    wait_client "$NAPPER" 100
    check "the slow request was answered: $(cat s14.drain.nap.log)" grep -q '^nap=3000 total=' s14.drain.nap.log
    end_case drain "died" 0
}

begin_case snapshot "killed while the healthy replicas give their state (R5)" 1 -R 20000 -- \
    -f ".r0.:slowget:1:1500" -f ".r2.:slowget:1:1500" && {
    kill_at snapshot line "^counter_svc: counter\.r0\.g1 taking 1500 ms over GET_STATE\$" \
        "^counter_svc: counter\.r2\.g1 taking 1500 ms over GET_STATE\$"
    end_case snapshot "died" 0
}

begin_case install "killed while it takes the state (R6)" 2 -R 20000 -- -f ".r2.g2:slowset:0:1500" && {
    kill_at install line "^counter_svc: counter\.r2\.g2 taking 1500 ms over SET_STATE\$"
    end_case install "set_state_send_error\($GONE\)" 0
}

begin_case verify "killed while it gives the state back, the last step before it is promoted (R6)" 0 -R 20000 -- \
    -f ".r0.g2:slowget:0:1500" && {
    kill_at verify line "^counter_svc: counter\.r0\.g2 taking 1500 ms over GET_STATE\$"
    end_case verify "get_state_send_error\($GONE\)" 0
}

# The drain with no fault. Generation 2 registers its name a second late; by then a request that takes five
# seconds is in flight, so the drain lasts about four, eight times the resync deadline of 500 ms. Nothing
# is late: the request has its own deadline (-d 6000), and the resync deadline runs from the end of the
# drain.
begin_case slowdrain "the drain outlasts the resync deadline and nobody is given up (-d above -R)" 0 \
    -d 6000 -R 500 -- -f ".r0.g2:late:0:1000" && {
    ./counter_client -N 5000 $SERVICE >s14.slowdrain.nap.log 2>&1 &
    NAPPER=$!
    if wait_until 100 resync_at drain 0 2; then
        sleep 1.5
        if resync_at drain 0 2 && reply_blocked "$NAPPER"; then
            ok "one and a half seconds on, three times the resync deadline, the drain still waits for the slow request and generation 2 (pid $RA_PID) is still there"
        else
            bad "the drain did not go on waiting for the slow request (resync_step=$(dstat resync_step) slot 0: $(dstat replica.0.state) gen=$(dstat replica.0.gen) resyncs_aborted=$(dstat resyncs_aborted))"
        fi
    else
        bad "the status device never showed the resync of generation 2 at step drain (resync_step=$(dstat resync_step))"
    fi
    wait_client "$NAPPER" 150
    check "the slow request was answered: $(cat s14.slowdrain.nap.log)" grep -q '^nap=5000 total=' s14.slowdrain.nap.log
    end_clean
}

echo "=== S14 part 2: faults of the replicas themselves at a step ==="

begin_case badget "a healthy replica gives a wrong snapshot, once" 1 -- -f ".r2.:badget:1" && {
    end_case snapshot "snapshot_mismatch" 1
    expect_log_count "counter_svc lines 'giving a wrong state'" "^counter_svc: counter.r2.g1 giving a wrong state" 1
}

# While slot 1 is resynced the two healthy replicas are slots 0 and 2, and it is the state of slot 0 that
# would be installed. The case above has the wrong snapshot come from slot 2; this one from slot 0.
begin_case badget0 "the healthy replica whose state would be installed gives a wrong snapshot, once" 1 -- \
    -f ".r0.:badget:1" && {
    end_case snapshot "snapshot_mismatch" 1
    expect_log_count "counter_svc lines 'giving a wrong state'" "^counter_svc: counter.r0.g1 giving a wrong state" 1
}

# A state that is right as far as the other one goes, and longer: the lengths must be compared, not only
# the bytes that both have.
begin_case longget0 "the healthy replica whose state would be installed gives a state one byte longer, once" 1 -- \
    -f ".r0.:longget:1" && {
    end_case snapshot "snapshot_mismatch" 1
    expect_log_count "counter_svc lines 'giving its state and one byte more'" \
        "^counter_svc: counter.r0.g1 giving its state and one byte more" 1
    expect_log "the two lengths differ by one" \
        "^tmr_proxy: snapshot mismatch: .*slot=0 gave 9 bytes .* slot=2 gave 8 bytes "
}

begin_case longget2 "the other healthy replica gives a state one byte longer, once" 1 -- -f ".r2.:longget:1" && {
    end_case snapshot "snapshot_mismatch" 1
    expect_log_count "counter_svc lines 'giving its state and one byte more'" \
        "^counter_svc: counter.r2.g1 giving its state and one byte more" 1
    expect_log "the two lengths differ by one" \
        "^tmr_proxy: snapshot mismatch: .*slot=0 gave 8 bytes .* slot=2 gave 9 bytes "
}

begin_case failset "the new replica refuses the state" 2 -- -f ".r2.g2:failset:0" && {
    end_case install "set_state_error\([^)]*\)" 0
    expect_log_count "counter_svc lines 'refusing SET_STATE'" "^counter_svc: counter.r2.g2 refusing SET_STATE" 1
}

begin_case exitset "the new replica dies while it takes the state" 0 -- -f ".r0.g2:exitset:0" && {
    end_case install "$DIED" 0
    expect_log_count "counter_svc lines 'exiting inside SET_STATE'" "^counter_svc: counter.r0.g2 exiting inside SET_STATE" 1
}

begin_case hangset "the new replica hangs while it takes the state" 1 -R 300 -- -f ".r1.g2:hangset:0" && {
    end_case install "timeout" 0
    expect_log_count "counter_svc lines 'hanging inside SET_STATE'" "^counter_svc: counter.r1.g2 hanging inside SET_STATE" 1
}

begin_case badset "the new replica keeps a wrong state" 2 -- -f ".r2.g2:badset:0" && {
    end_case verify "verify_mismatch" 0
    expect_log_count "counter_svc lines 'keeping a wrong state'" "^counter_svc: counter.r2.g2 keeping a wrong state" 1
}

# What it gives back is right as far as the state it was given goes, and one byte longer.
begin_case longset "the new replica keeps the state with a byte added" 2 -- -f ".r2.g2:longset:0" && {
    end_case verify "verify_mismatch" 0
    expect_log_count "counter_svc lines 'keeping the state with one byte added'" \
        "^counter_svc: counter.r2.g2 keeping the state with one byte added" 1
}

begin_case exitget "the new replica dies while it gives the state back" 0 -- -f ".r0.g2:exitget:0" && {
    end_case verify "$DIED" 0
    expect_log_count "counter_svc lines 'exiting inside GET_STATE'" "^counter_svc: counter.r0.g2 exiting inside GET_STATE" 1
}

begin_case hangget "the new replica hangs while it gives the state back" 1 -R 300 -- -f ".r1.g2:hangget:0" && {
    end_case verify "timeout" 0
    expect_log_count "counter_svc lines 'hanging inside GET_STATE'" "^counter_svc: counter.r1.g2 hanging inside GET_STATE" 1
}

echo "=== S14 part 3: every new generation refuses the state ==="
begin_case always "every later generation refuses the state" 1 -- -f ".r1.:failset:0" && {
    wait_until 300 dstat_is "replica.1.state" FAILED || bad "slot 1 did not become FAILED (state=$(dstat replica.1.state))"
    P=$(progress_of "$CLOG")
    wait_until 100 progress_past "$CLOG" $((P + 200)) || bad "the client did not go on with two replicas"
    kill -TERM "$BG"
    wait_client "$BG" 100
    expect_client_clean "$CLOG"
    expect_totals "$(client_acked "$CLOG")" "0 2"
    expect_dstat mode DUPLEX
    expect_dstat replica.1.state FAILED
    expect_svc_count 2 "two counter_svc processes are left"
    stop_proxy
    proxy_events
    expect_log_count "resyncs given up at step install" \
        "^tmr_proxy: resync aborted: slot=1 gen=[2-6] step=install kind=set_state_error\([^)]*\) mode=DUPLEX\$" 5
    expect_stat mode DUPLEX
    expect_stat resyncs_started 5
    expect_stat resyncs_aborted 5
    expect_stat resyncs_completed 0
    expect_stat starts_failed 5
    expect_stat restarts 0
    expect_stat replicas_failed 1
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat no_majority 0
    expect_stat refused 0
}

echo "=== S14 part 3: the two healthy replicas never give the same state ==="
# Slot 2 misreads its state in every GET_STATE; what it holds stays right. Nothing says which of the two
# is wrong, so neither is taken out, the new replica cannot be given a state, and each try is counted.
begin_case differ "every snapshot of one healthy replica differs from the other's" 1 -- -f ".r2.:badget:0" && {
    wait_until 300 dstat_is "replica.1.state" FAILED || bad "slot 1 did not become FAILED (state=$(dstat replica.1.state))"
    P=$(progress_of "$CLOG")
    wait_until 100 progress_past "$CLOG" $((P + 200)) || bad "the client did not go on with two replicas"
    kill -TERM "$BG"
    wait_client "$BG" 100
    expect_client_clean "$CLOG"
    expect_totals "$(client_acked "$CLOG")" "0 2"
    expect_dstat mode DUPLEX
    expect_dstat replica.0.state HEALTHY
    expect_dstat replica.1.state FAILED
    expect_dstat replica.2.state HEALTHY
    expect_dstat snapshot_mismatch 5
    # The log may still hold lines of proxies that have ended; this proxy's lines carry its pid.
    slog2info -b tmr_proxy 2>&1 | grep " tmr_proxy\.$PROXY " | grep ' snapshot mismatch: ' >s14.differ.slog.log
    sed 's/  */ /g' s14.differ.slog.log
    check "slog2: five snapshot mismatches, each a fault event (code 1)" \
        [ "$(grep -E -c ' 1 +snapshot mismatch: count=[0-9]+ slot=0 gave 8 bytes .* slot=2 gave 8 bytes ' s14.differ.slog.log)" -eq 5 ]
    check "slog2: they are numbered 1 to 5, and the last number is what the status device shows" \
        [ "$(sed -n 's/.* snapshot mismatch: count=\([0-9]*\) .*/\1/p' s14.differ.slog.log | tr '\n' ' ')" = "1 2 3 4 5 " ]
    stop_proxy
    proxy_events
    expect_log_count "resyncs given up at step snapshot" \
        "^tmr_proxy: resync aborted: slot=1 gen=[2-6] step=snapshot kind=snapshot_mismatch mode=DUPLEX\$" 5
    expect_log_count "snapshot mismatches in the proxy's own log" "^tmr_proxy: snapshot mismatch: count=[1-5] " 5
    expect_stat mode DUPLEX
    expect_stat snapshot_mismatch 5
    expect_stat resyncs_started 5
    expect_stat resyncs_aborted 5
    expect_stat resyncs_completed 0
    expect_stat starts_failed 5
    expect_stat restarts 0
    expect_stat replicas_failed 1
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_mismatch 0
    expect_stat no_majority 0
    expect_stat refused 0
}

echo "=== S14 part 4: a healthy replica announces its state and sends none of it ==="
# The buffer the proxy receives a state into has held a state before: the one of the resync before. If
# it were not cleared, an answer that says "8 bytes" and carries none would leave that old state in it,
# and the old state would pass for the new one. So: one resync that fills the buffers; no request after
# it, so that the old state is also the right one; then a second resync in which slot 2 answers GET_STATE
# with a length and no bytes. That must be a snapshot mismatch. The third resync is honest again.
wanted thin && CASE=$((CASE + 1)) \
    && echo "== S14 case $CASE: an answer to GET_STATE that carries no state (slot 1 is resynced, slot 2 answers) ==" \
    && start_proxy s14.thin.proxy.log -- -f ".r2.:thinget:2" && {
    ./counter_client $SERVICE 100 >s14.thin.client.log 2>&1
    expect_client s14.thin.client.log 100
    T=$(sed -n 's/^counter_client: .* last_total=\([0-9]*\) .*/\1/p' s14.thin.client.log)
    inject kill 1
    wait_until 100 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 1 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]" \
        || bad "the first resync was not completed (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed))"
    expect_replica 1 HEALTHY 2
    inject kill 1
    wait_until 100 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 2 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]" \
        || bad "no resync was completed after the second kill (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted))"
    expect_replica 1 HEALTHY 4
    expect_dstat snapshot_mismatch 1
    expect_totals "$T"
    ./counter_client $SERVICE 50 >s14.thin.client.2.log 2>&1
    expect_client s14.thin.client.2.log 50
    check "the second client was answered from the total the first one left ($T)" grep -q " first_total=$T " s14.thin.client.2.log
    stop_proxy
    proxy_events
    expect_log_count "counter_svc lines 'giving the length of its state and no byte of it'" \
        "^counter_svc: counter.r2.g1 giving the length of its state and no byte of it" 1
    expect_log "the answer without bytes was not taken for a state" \
        "^tmr_proxy: snapshot mismatch: .*slot=0 gave 8 bytes digest=[0-9a-f]*, slot=2 gave 8 bytes digest=[0-9a-f]*;"
    expect_log "the resync of generation 3 was given up at step snapshot" \
        "^tmr_proxy: resync aborted: slot=1 gen=3 step=snapshot kind=snapshot_mismatch mode=DUPLEX\$"
    expect_log "the resync of generation 4 was completed" \
        "^tmr_proxy: resync completed: slot=1 gen=4 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat snapshot_mismatch 1
    expect_stat resyncs_started 3
    expect_stat resyncs_aborted 1
    expect_stat resyncs_completed 2
    expect_stat starts_failed 1
    expect_stat restarts 2
    expect_stat faults_detected 2
    expect_stat faults_masked 2
    expect_stat no_majority 0
    expect_stat refused 0
}

echo "=== S14 part 5: a state of 0 bytes ==="
# counter_svc -Z gives and takes an empty state. That is only right for a service that keeps nothing, so
# the client sends MIX requests, which are answered from the request alone.
wanted empty && CASE=$((CASE + 1)) \
    && echo "== S14 case $CASE: a replica of a service with an empty state is killed and resynced (slot 1) ==" \
    && start_proxy s14.empty.proxy.log -- -Z && {
    CLOG=s14.empty.client.log
    ./counter_client -x -w 1000 $SERVICE 0 >"$CLOG" 2>&1 &
    BG=$!
    wait_until 100 grep -q '^progress 200$' "$CLOG" || bad "the client did not get under way"
    expect_dstat state_contract yes
    inject kill 1
    wait_until 100 sh -c "[ \"\$(sed -n 's/^resyncs_completed=//p' $STATUS)\" = 1 ] && [ \"\$(sed -n 's/^mode=//p' $STATUS)\" = TRIPLEX ]" \
        || bad "the resync was not completed (mode=$(dstat mode) resyncs_completed=$(dstat resyncs_completed) resyncs_aborted=$(dstat resyncs_aborted))"
    P=$(progress_of "$CLOG")
    wait_until 100 progress_past "$CLOG" $((P + 200)) || bad "the client did not go on after the resync"
    kill -TERM "$BG"
    wait_client "$BG" 100
    expect_client_clean "$CLOG"
    expect_replica 1 HEALTHY 2
    expect_dstat mode TRIPLEX
    stop_proxy
    proxy_events
    expect_log "the resync was completed with a state of 0 bytes" \
        "^tmr_proxy: resync completed: slot=1 gen=2 bytes=0 .*state=HEALTHY mode=TRIPLEX\$"
    expect_stat mode TRIPLEX
    expect_stat resyncs_started 1
    expect_stat resyncs_aborted 0
    expect_stat resyncs_completed 1
    expect_stat snapshot_mismatch 0
    expect_stat starts_failed 0
    expect_stat restarts 1
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat no_majority 0
    expect_stat refused 0
}
finish S14
