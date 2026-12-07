#!/bin/sh
# S1 (PLAN.md 7.2): 10,000 requests, no faults.
# Passes when every reply is correct and the proxy recorded no mismatch.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

echo "== S1: 10000 requests through the proxy, no faults =="
kill_leftovers
start_proxy s01.proxy.log || finish S1
./counter_client $SERVICE 10000 >s01.client.log 2>&1
CLIENT_RC=$?
stop_proxy
grep -v '^progress' s01.client.log
proxy_events

check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s01.client.log 10000
expect_stat mode TRIPLEX
expect_stat faults_detected 0
expect_stat detect_mismatch 0
expect_stat suspects 0
expect_stat no_majority 0
expect_stat refused 0
check "proxy: every message received was answered by a vote (received=$(pstat received) voted=$(pstat voted))" \
    [ "$(pstat received)" = "$(pstat voted)" ]
expect_states HEALTHY HEALTHY HEALTHY
check "proxy exit status 0" [ "$PROXY_RC" -eq 0 ]
finish S1
