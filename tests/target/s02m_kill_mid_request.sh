#!/bin/sh
# S2M: a kill that is certain to land in the middle of a request, once for
# each slot. Not in the plan's original list; added on 24 November.
#
# The replica in the chosen slot is started with a test option that makes it
# stop inside ADD request 500, after receiving it and before replying. The
# proxy's worker thread for that slot is then REPLY-blocked on it. The script
# checks that state with pidin and only then sends SIGKILL.
#
# The request deadline is set to 30 s so that the deadline cannot be what
# removes the replica: this test is about the kill. It runs with -r off:
# the test option would stop every later generation in its own request 500.
# Passes when the client sees 0 wrong and 0 errors and the proxy reports one
# fault, masked, found as a crash and not as a timeout.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

N=2000
AT=500
kill_leftovers
for SLOT in 0 1 2; do
    echo "== S2M: replica in slot $SLOT killed inside request $AT =="
    start_proxy s02m.proxy.$SLOT.log -d 30000 -r off -- -f ".r$SLOT.:pause:$AT" || finish S2M
    ./counter_client $SERVICE $N >s02m.client.$SLOT.log 2>&1 &
    CLIENT=$!
    wait_until 600 grep -q "pausing in request $AT\$" "$PLOG" || bad "the replica did not reach request $AT"
    VICTIM=$(replica_pid $SLOT)
    wait_until 50 sh -c "pidin -P tmr_proxy -F '%h %J %B' | grep -q 'worker$SLOT  *REPLY  *$VICTIM'"
    WORKER=$(pidin -P tmr_proxy -F "%b %h %p %J %B" | grep "worker$SLOT ")
    echo "-- the proxy's thread for slot $SLOT (tid name prio state blocked-on): $WORKER"
    echo "-- the replica: $(pidin -p "$VICTIM" -F '%a %N %p %J %B' | sed 1d)"
    check "pidin showed worker$SLOT waiting on the replica (pid $VICTIM) at the moment of the kill" \
        sh -c "echo '$WORKER' | grep -q 'REPLY  *$VICTIM'"
    kill -KILL "$VICTIM"
    wait $CLIENT
    CLIENT_RC=$?
    stop_proxy
    grep -v '^progress' s02m.client.$SLOT.log
    proxy_events

    check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
    expect_client s02m.client.$SLOT.log $N
    expect_states $(states_with_down $SLOT)
    expect_stat mode DUPLEX
    expect_stat faults_detected 1
    expect_stat faults_masked 1
    expect_stat detect_crash 1
    expect_stat detect_timeout 0
    expect_stat no_majority 0
    expect_stat refused 0
done
finish S2M
