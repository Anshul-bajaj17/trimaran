#!/bin/sh
# S8 (PLAN.md 7.2): a client at priority P asks the service which priority it
# is running the request at. Passes when the service reports P for every P
# tried, below and above the replicas' base priority. The answer is voted like any other, so
# it is delivered only if two replicas report the same priority.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

PRIOS="3 7 10 14 21 40"
echo "== S8: the service reports the priority of the client of each request =="
kill_leftovers
start_proxy s08.proxy.log || finish S8
echo "-- replicas before any request (pid name prio state): base priority --"
pidin -P counter_svc -F "%a %N %p %J" | sed 1d
./prio_check $SERVICE $PRIOS >s08.client.log 2>&1
CLIENT_RC=$?
stop_proxy
cat s08.client.log
proxy_events

check "prio_check exit status 0" [ "$CLIENT_RC" -eq 0 ]
for P in $PRIOS; do
    check "client priority $P: the service reported priority $P" \
        grep -q "^prio_check: client priority $P: the service ran the request at $P: ok\$" s08.client.log
done
expect_stat faults_detected 0
expect_stat detect_mismatch 0
expect_stat suspects 0
expect_states HEALTHY HEALTHY HEALTHY
finish S8
