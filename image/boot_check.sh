#!/bin/sh
# The boot check of the image that make image builds (PLAN.md section 8, stage 7).
# Run on the QNX target at the end of system startup, from the image's post_start snippet
# (image/post_start.custom), as "boot_check.sh boot". By hand: sh /tmp/tmr/boot_check.sh
#
# It shows, on the console of every boot, that the programs in the image run on this system: it starts
# tmr_proxy with three replicas of the counter service, sends 2,000 requests, kills one replica with
# SIGKILL on the way, and requires every answer to be right, the fault masked, and the replica replaced
# and given the state of the two others. Then it stops everything it started. It is the M1 test with
# the restart of stages 3 and 4, in a few seconds. Counts and pass/fail only.
#
# The console gets a few lines and the verdict; everything is in boot_check.log beside this script.
#
# It holds the VM's lock (scripts/env.sh, PLAN.md 6.10.2) while it runs, so a run started from the build
# host in those seconds is refused and not disturbed. Called with "boot" it first removes a lock that is
# there: no run outlives a boot of the VM, and /tmp is kept across boots.
TMR_TEST_LIMIT=${TMR_TEST_LIMIT:-90}
cd "$(dirname "$0")" || exit 2

if [ "$1" = run ]; then
    # The check itself, with the test library and its time limit. Started below, into the log.
    . ./lib.sh
    echo "== boot check: $(cat ./BUILD 2>/dev/null || echo 'no BUILD file') =="
    uname -a
    kill_leftovers
    start_proxy boot_check.proxy.log || finish BOOT
    if [ -f /proc/boot/secpol.bin ]; then
        # The image holds a security policy (image/tmr.secpol): it must be in force, and the group typed by it.
        check "the image's security policy is in force ($(./policy_probe id 2>&1))" policy_in_force
        check "the proxy has the type tmr_proxy_t (it has '$(type_of "$PROXY")')" [ "$(type_of "$PROXY")" = tmr_proxy_t ]
        for BS in 0 1 2; do
            check "the replica of slot $BS has the type tmr_replica_t (it has '$(type_of "$(dstat replica.$BS.pid)")')" \
                [ "$(type_of "$(dstat replica.$BS.pid)")" = tmr_replica_t ]
        done
    else
        echo "-- no security policy in this image --"
    fi
    ./counter_client -w 500 $SERVICE 2000 >boot_check.client.log 2>&1 &
    CLIENT=$!
    wait_until 100 progress_past boot_check.client.log 499 || bad "the client did not reach request 500"
    VICTIM=$(dstat replica.1.pid)
    kill -KILL "$VICTIM"
    echo "-- sent SIGKILL to pid $VICTIM (slot 1); the client's last line then: '$(last_progress boot_check.client.log)' --"
    wait_client "$CLIENT" 600
    grep -v '^progress' boot_check.client.log
    expect_client boot_check.client.log 2000
    wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
    show_processes
    cat "$STATUS"
    expect_dstat mode TRIPLEX
    expect_dstat faults_detected 1
    expect_dstat faults_masked 1
    expect_dstat restarts 1
    expect_dstat resyncs_completed 1
    expect_dstat no_majority 0
    expect_dstat refused 0
    expect_replica 1 HEALTHY 2
    check "the killed process is gone (/proc/$VICTIM)" [ ! -e "/proc/$VICTIM" ]
    expect_totals "$(client_acked boot_check.client.log)"
    stop_proxy
    proxy_events
    check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
    finish BOOT
fi

LOCK=/tmp/tmr-lock
[ "$1" = boot ] && rm -rf "$LOCK"
if ! mkdir "$LOCK" 2>/dev/null; then
    echo "tmr boot check: not run, the VM is in use by: $(cat $LOCK/owner 2>/dev/null)"
    exit 1
fi
echo "$(hostname):$$:$(date +%s) the image's boot check" >$LOCK/owner

TMR_TEST_LIMIT=$TMR_TEST_LIMIT sh ./boot_check.sh run >boot_check.log 2>&1
RC=$?
rm -rf "$LOCK"

N_OK=$(grep -c '^  ok:' boot_check.log)
N_BAD=$(grep -c '^  FAIL:' boot_check.log)
echo
echo "Trimaran boot check: $(cat ./BUILD 2>/dev/null)"
grep '^counter_client: requests=' boot_check.log
grep '^tmr_proxy: stats ' boot_check.log | sed 's/ pulses_dropped=.*//'
grep '^  FAIL:' boot_check.log
if [ "$RC" -eq 0 ] && [ "$N_BAD" -eq 0 ] && grep -q '^BOOT PASS$' boot_check.log; then
    echo "tmr boot check: PASS ($N_OK checks; one replica killed, masked, replaced and resynced). Log: $PWD/boot_check.log"
else
    echo "tmr boot check: FAIL ($N_BAD of $((N_OK + N_BAD)) checks failed). Log: $PWD/boot_check.log"
    RC=1
fi
echo
exit "$RC"
