#!/bin/sh
# S39: the supervisor priority limit is 63 (TMR_MAX_PRIO) and 63 itself is allowed:
# tmr_proxy -P 63 must form the group and serve, while -P 64 is refused with status 2.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

echo "== S39: tmr_proxy -P 63 is accepted, -P 64 is refused =="
kill_leftovers

./tmr_proxy -P 64 $SERVICE ./counter_svc >s39.p64.log 2>&1
RC64=$?
cat s39.p64.log
check "-P 64 is refused with exit status 2" [ "$RC64" -eq 2 ]
kill_leftovers

./tmr_proxy -P 63 $SERVICE ./counter_svc >s39.p63.log 2>&1 &
PROXY63=$!
./prio_check $SERVICE 10 >s39.client.log 2>&1
CLIENT_RC=$?
ALIVE=1
kill -0 $PROXY63 2>/dev/null || ALIVE=0
kill -TERM $PROXY63 2>/dev/null
wait $PROXY63 2>/dev/null
cat s39.client.log
cat s39.p63.log
kill_leftovers

check "-P 63: the proxy kept running" [ "$ALIVE" -eq 1 ]
check "-P 63: a client was served through the proxy" [ "$CLIENT_RC" -eq 0 ]
check "-P 63: no refusal message" sh -c '! grep -q "needs the ability PRIORITY" s39.p63.log'
finish S39
