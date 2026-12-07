#!/bin/sh
# S36: the state contract is shown by the PING pong's magic and version, not by a status-0 reply.
# A service without libtmr_replica that answers every message with status 0 and no bytes
# (edge_client serve) must be taken as having NO state contract: state_contract=no.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

echo "== S36: a service that answers PING with an empty status-0 reply has no state contract =="
kill_leftovers
slay -f -Q -s SIGKILL edge_client >/dev/null 2>&1
NAME=nocontract
ST=/dev/tmr/$NAME/status
./tmr_proxy $NAME ./edge_client serve >s36.proxy.log 2>&1 &
P36=$!
wait_until 100 grep -q '^mode=TRIPLEX' $ST || bad "the group did not reach TRIPLEX"
cat $ST 2>/dev/null | grep -E '^(mode|state_contract)='
check "status shows state_contract=no for a reply with no magic" grep -q '^state_contract=no$' $ST
check "status does not show state_contract=yes" sh -c "! grep -q '^state_contract=yes' $ST"
kill -TERM $P36 >/dev/null 2>&1
wait $P36 >/dev/null 2>&1
slay -f -Q -s SIGKILL edge_client >/dev/null 2>&1
cat s36.proxy.log
finish S36
