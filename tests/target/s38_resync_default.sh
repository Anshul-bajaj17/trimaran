#!/bin/sh
# S38: the default resync deadline (-R not given) is 1000 ms. A state copy whose
# source replicas take 700 ms to give their state must complete under the default
# and not be given up. The first generations are slow over their state; the
# replacement (generation 2) is not.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

kill_leftovers
echo "== S38: a resync whose state is given after 700 ms completes under the default -R =="
start_proxy s38.proxy.log -- -f .g1:slowget:0:700 || finish S38
./counter_client $SERVICE 20 >s38.client.1.log 2>&1
expect_client s38.client.1.log 20
kill -KILL "$(dstat replica.2.pid)"
wait_until 100 dstat_is resyncs_completed 1 || bad "slot 2 was not resynced (mode=$(dstat mode) completed=$(dstat resyncs_completed) aborted=$(dstat resyncs_aborted))"
expect_dstat resyncs_completed 1
expect_dstat resyncs_aborted 0
expect_dstat mode TRIPLEX
./counter_client -s $SERVICE 20 >s38.client.2.log 2>&1
expect_client s38.client.2.log 20
stop_proxy
finish S38
