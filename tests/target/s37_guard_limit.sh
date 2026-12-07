#!/bin/sh
# S37: the intake guard's limit is twice the sum of the request deadline and the RESYNC deadline,
# and one second of grace (README: what this does not do; intake_guard() in src/proxy/voter.c).
# A state scrub closes intake while the digests are fetched, which the design bounds by -R.
# Here -d 100, -t 400, -R 4000, and every first-generation replica takes 2600 ms over a DIGEST,
# so intake is closed about 2.6 s: inside the resync deadline and far inside 2(d+R)+1s = 9.2 s,
# but beyond 2(d+t)+1s = 2.0 s, which is what the limit would be if it were built from the start
# deadline. The proxy must not end itself, and the scrub must complete.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

kill_leftovers
echo "== S37: a closed intake longer than 2(d+t)+1s but inside 2(d+R)+1s must not end the proxy =="
start_proxy s37.proxy.log -d 100 -t 400 -R 4000 -s 10 -- -f .g1:slowget:0:2600 || finish S37
./counter_client $SERVICE 30 >s37.client.log 2>&1
CLIENT_RC=$?
check "client exit status 0" [ "$CLIENT_RC" -eq 0 ]
expect_client s37.client.log 30
wait_until 150 sh -c '[ "$(cat '"$STATUS"' 2>/dev/null | sed -n "s/^scrubs_completed=//p")" -ge 1 ] 2>/dev/null' \
    || echo "-- scrubs_completed not seen to rise (scrubs_completed=$(dstat scrubs_completed)) --"
sleep 4
check "the proxy is still running" running "$PROXY"
if grep -q 'fatal' "$PLOG"; then
    bad "the proxy's log has a fatal line: $(grep fatal "$PLOG" | head -1)"
else
    ok "no fatal line in the proxy's log"
fi
check "at least one scrub was completed (scrubs_completed=$(dstat scrubs_completed))" \
    [ "$(dstat scrubs_completed)" -ge 1 ]
expect_dstat mode TRIPLEX
stop_proxy
check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
finish S37
