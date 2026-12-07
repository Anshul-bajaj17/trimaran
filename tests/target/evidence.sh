#!/bin/sh
# The target's part of make evidence (scripts/evidence.sh; PLAN.md section 8 and 12.1): what the system
# is, and one protected group seen from outside while a fault is masked and repaired.
# It prints what the QNX tools show (uname, pidin, the path space, the status device, slog2info) and
# makes a few checks so that the transcript cannot be of a run that went wrong. Counts and pass/fail
# only; nothing is timed. The scenario tests are the tests; this is a record to read.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

# pidin's format, by its 8.0 page: %a pid, %b tid, %e parent pid, %N short name, %h thread name,
# %p priority, %J state, %B what the thread is blocked on (for SEND and REPLY a process id).
threads() {
    echo "pid tid ppid name thread prio state blocked-on:"
    pidin -P tmr_proxy -F "%a %b %e %N %h %p %J %B" | sed 1d
    for th_n in counter_svc counter_client; do
        pidin -P $th_n -F "%a %b %e %N %h %p %J %B" | sed 1d
    done
}

echo "== system =="
uname -a
pidin info
echo "-- programs on the target: $PWD --"
cat ./BUILD 2>/dev/null || echo "(no BUILD file: the programs were copied by make deploy, not built into the image)"
if [ -f ./boot_check.log ]; then
    echo "-- the image's boot check at the last boot that ran it (boot_check.log) --"
    grep -E '^== boot check|^counter_client: requests=|^BOOT (PASS|FAIL)|^  FAIL:' ./boot_check.log
    echo "checks: $(grep -c '^  ok:' ./boot_check.log) ok, $(grep -c '^  FAIL:' ./boot_check.log) failed"
fi

echo "== a protected group: tmr_proxy -s 100 counter ./counter_svc =="
kill_leftovers
start_proxy evidence.proxy.log -s 100 || finish EVIDENCE
echo "-- names (name_attach): /dev/name/local --"
ls /dev/name/local
echo "-- the resource manager's files: /dev/tmr/$SERVICE --"
ls -l /dev/tmr/$SERVICE
echo "-- processes and threads, idle --"
threads
echo "-- cat $STATUS --"
cat "$STATUS"

echo "== a client at priority 12; the replica in slot 2 is killed while it runs =="
./counter_client -p 12 -w 500 $SERVICE 2000 >evidence.client.log 2>&1 &
CLIENT=$!
wait_until 100 progress_past evidence.client.log 499 || bad "the client did not reach request 500"
echo "-- processes and threads, with the client's request in flight or between two --"
threads
VICTIM=$(dstat replica.2.pid)
kill -KILL "$VICTIM"
echo "-- sent SIGKILL to pid $VICTIM (slot 2); the client's last line then: '$(last_progress evidence.client.log)' --"
wait_client "$CLIENT" 600
grep -v '^progress' evidence.client.log
expect_client evidence.client.log 2000
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
expect_replica 2 HEALTHY 2
expect_dstat faults_masked 1
expect_dstat resyncs_completed 1

echo "== the operator's file: echo 'restart 0' >/dev/tmr/$SERVICE/ctl =="
echo "restart 0" >/dev/tmr/$SERVICE/ctl
wait_until 100 dstat_is operator_restarts 1 || bad "the command was not carried out"
wait_until 100 dstat_is mode TRIPLEX || bad "the group did not return to TRIPLEX"
expect_replica 0 HEALTHY 2
expect_dstat ctl_accepted 1
expect_dstat faults_detected 1
echo "-- processes and threads afterwards --"
threads
echo "-- cat $STATUS --"
cat "$STATUS"
expect_totals "$(client_acked evidence.client.log)"

echo "== slog2info -b tmr_proxy, the lines of this proxy (pid $PROXY) =="
slog2info -b tmr_proxy >evidence.slog2.log 2>&1
grep " tmr_proxy\.$PROXY " evidence.slog2.log
check "slog2 holds the fault as an event of this proxy" grep -q " tmr_proxy\.$PROXY .*fault: .*slot=2" evidence.slog2.log
check "slog2 holds the operator's command" grep -q " tmr_proxy\.$PROXY .*operator: " evidence.slog2.log

stop_proxy
echo "== the proxy's log from the moment it served =="
proxy_events
check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
expect_stat no_majority 0
expect_stat refused 0
finish EVIDENCE
