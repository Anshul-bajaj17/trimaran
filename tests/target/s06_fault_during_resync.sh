#!/bin/sh
# S6 (PLAN.md 7.2): a second fault during a resync. With the counter client,
# and since stage 5 with the lander simulation as well (parts 4 and 5).
#
# A replica has been lost and its replacement is being brought up to date
# from the two that are left, when one of those two fails as well. Now only
# one replica holds the state, and nobody can check it. The proxy must give
# the resync up, stop the new replica, refuse every request with EIO from
# then on and report SAFE_STOP. (A fault of the new replica itself during
# the resync is a different case: the pair goes on. That is test S14.)
#
#   part 1  one of the two healthy replicas dies while it gives its state
#   part 2  one of them is killed from outside while the new replica takes
#           the state: the script waits until the status device shows the
#           resync at step "install", and then sends SIGKILL
#   part 3  one of them hangs while it gives its state; the resync deadline
#           (300 ms here) finds it
#   part 4  the lander: guidance_svc in slot 0 crashes at tick 100, and the
#           replica in slot 1 exits while it gives its state to the new one
#   part 5  the lander: the same, with slot 2 hanging while it gives its
#           state; resync deadline 300 ms
# Passes when, in each part,
#   - the client: 0 wrong; every request was either answered correctly or
#     refused with EIO; at least one of each
#   - the proxy: the resync given up, SAFE_STOP, and it refused exactly the
#     requests the client saw fail; a client that comes afterwards is
#     refused as well
#   - one replica is left, and the total it holds is the sum of the requests
#     that were answered: a refused request was applied nowhere
#   - parts 4 and 5: the lander keeps ticking, sees no wrong answer, flies by
#     its backup law from the first refusal and lands; the requests it saw
#     refused are exactly those the proxy refused or could not decide
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000

# first_fault <tag> <slot> [proxy options...] [-- service options...]
# Starts the proxy and a paced client, and kills the replica in <slot> between two of its requests.
first_fault() {
    TAG=$1
    SLOT=$2
    shift 2
    start_proxy "s06.proxy.$TAG.log" "$@" || finish S6
    CLOG=s06.client.$TAG.log
    ./counter_client -w 2000 $SERVICE $N >"$CLOG" 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q '^progress 500$' "$CLOG" || bad "the client did not reach request 500"
    hold_client $CLIENT
    inject kill "$SLOT"
}

# after_second_fault <slot left> <step> <fault pattern> <detect_crash> <detect_timeout>
after_second_fault() {
    wait_until 100 dstat_is mode SAFE_STOP || bad "the group did not go to SAFE_STOP (mode=$(dstat mode) resync_step=$(dstat resync_step))"
    release_client $CLIENT
    # In SAFE_STOP every request is refused at once, so the client is soon through. If the proxy has
    # stopped taking requests instead, that is a failure, and the client must not be waited for for ever.
    wait_client $CLIENT 300
    grep -v '^progress' "$CLOG"
    client_counts "$CLOG"
    check "client: 0 wrong (requests=$C_SENT correct=$C_CORRECT wrong=$C_WRONG errors=$C_ERRORS)" [ "$C_WRONG" -eq 0 ]
    check "client: every request was answered correctly or refused" [ $((C_CORRECT + C_ERRORS)) -eq "$C_SENT" ]
    check "client: some requests were answered and some refused" [ "$C_CORRECT" -gt 0 -a "$C_ERRORS" -gt 0 ]
    check "client: the refusal is EIO" grep -q 'failed: Input/output error$' "$CLOG"
    expect_dstat mode SAFE_STOP
    expect_dstat refused "$C_ERRORS"
    asf_late=$(bounded 100 ./counter_client -g $SERVICE 2>&1)
    check "a client that comes afterwards is refused with EIO ($(echo "$asf_late" | head -1))" \
        sh -c "echo '$asf_late' | grep -q 'cannot read the total: Input/output error'"
    expect_dstat "replica.$1.state" HEALTHY
    expect_dstat resync_step idle
    wait_until 50 svc_count_is 1
    check "one counter_svc process is left" svc_count_is 1
    asf_t=$(replica_total "$1")
    check "the remaining replica holds what was acknowledged: total=$asf_t acked_sum=$(client_acked "$CLOG")" \
        [ "$asf_t" = "$(client_acked "$CLOG")" ]
    stop_proxy
    proxy_events
    expect_log "the second fault" "^tmr_proxy: fault: slot=[0-2] gen=1 .*kind=($3) .*masked=no mode=SAFE_STOP\$"
    expect_log "the resync was given up at step $2" \
        "^tmr_proxy: resync aborted: slot=$SLOT gen=2 step=$2 kind=donor_lost mode=SAFE_STOP\$"
    expect_stat mode SAFE_STOP
    expect_stat faults_detected 2
    expect_stat faults_masked 1
    expect_stat detect_crash "$4"
    expect_stat detect_timeout "$5"
    expect_stat no_majority 0
    expect_stat resyncs_started 1
    expect_stat resyncs_aborted 1
    expect_stat resyncs_completed 0
    expect_stat snapshot_mismatch 0
    expect_stat restarts 0
}

DIED='died|[a-z_]*send_error\([^)]*\)'
kill_leftovers

echo "== S6 part 1: a healthy replica dies while it gives its state =="
first_fault 1 1 -- -f ".r0.:exitget:1"
after_second_fault 2 snapshot "$DIED" 2 0
expect_log "counter_svc says so" "^counter_svc: counter.r0.g1 exiting inside GET_STATE\$"

echo "== S6 part 2: a healthy replica is killed while the new one takes the state =="
first_fault 2 2 -R 20000 -- -f ".r2.g2:slowset:0:1500"
if wait_until 100 resync_at install 2 2; then
    inject kill 1
    echo "-- status device: resync_step=install resync_slot=2: SIGKILL sent to the replica in slot 1"
else
    bad "the status device never showed the resync at step install (resync_step=$(dstat resync_step))"
fi
after_second_fault 0 install "$DIED" 2 0

echo "== S6 part 3: a healthy replica hangs while it gives its state =="
first_fault 3 0 -R 300 -- -f ".r2.:hangget:1"
after_second_fault 1 snapshot "get_state_timeout" 1 1
expect_log "counter_svc says so" "^counter_svc: counter.r2.g1 hanging inside GET_STATE\$"

echo "== S6 part 4: the lander; a healthy replica exits while it gives its state =="
start_guidance s06.proxy.4.log -- -S 1 -F 0:crash:100 -F 1:exitget:0 || finish S6
fly s06.lander.4.log -S 1 -p 5 guidance.tmr
stop_proxy
proxy_events
expect_log "the first fault" "^tmr_proxy: fault: slot=0 gen=1 .*seq=100 .*masked=yes mode=DUPLEX\$"
expect_log "the resync was given up" "^tmr_proxy: resync aborted: slot=0 gen=2 step=snapshot kind=donor_lost mode=SAFE_STOP\$"
expect_log "guidance_svc says so" "^guidance_svc: guidance.tmr.r1.g1 fault seed=1 tick=[0-9]* kind=exitget\$"
expect_lander_safe_stop s06.lander.4.log
expect_stat faults_detected 2
expect_stat resyncs_completed 0

echo "== S6 part 5: the lander; a healthy replica hangs while it gives its state =="
start_guidance s06.proxy.5.log -R 300 -- -S 1 -F 0:crash:100 -F 2:hangget:0 || finish S6
fly s06.lander.5.log -S 1 -p 5 guidance.tmr
stop_proxy
proxy_events
expect_log "the second fault" "^tmr_proxy: fault: slot=2 gen=1 .*kind=get_state_timeout .*masked=no mode=SAFE_STOP\$"
expect_log "the resync was given up" "^tmr_proxy: resync aborted: slot=0 gen=2 step=snapshot kind=donor_lost mode=SAFE_STOP\$"
expect_lander_safe_stop s06.lander.5.log
expect_stat faults_detected 2
expect_stat resyncs_completed 0
finish S6
