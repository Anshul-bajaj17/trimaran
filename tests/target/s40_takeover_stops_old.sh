#!/bin/sh
# S40: a take-over under -k stops the old replicas with a signal that cannot be caught, ignored or blocked.
# The service here ignores SIGTERM: a wrapper sets the ignore and then execs counter_svc (an ignored signal
# stays ignored across exec). After the proxy is killed and started again, the old replicas must be gone.
# A proxy that only asks them to end with SIGTERM leaves them running.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

if ! policy_in_force; then
    echo "== S40: no security policy is in force on this target: tmr_proxy -k does not start here, nothing to check =="
    [ -n "${S40_NEED_POLICY:-}" ] && bad "this run needs the security policy; build the image with scripts/image.sh"
    finish S40
fi

total_now() {
    ./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p'
}

alive() {
    al_n=0
    for al_p in "$@"; do
        [ "${al_p:-0}" -gt 0 ] && [ -e "/proc/$al_p" ] && al_n=$((al_n + 1))
    done
    echo $al_n
}

WRAP=./s40_svc.sh
cat >"$WRAP" <<'EOF'
#!/bin/sh
trap '' TERM
exec ./counter_svc "$@"
EOF
chmod 755 "$WRAP"

echo "== S40 setup: a normal group is formed and stopped in order, so that the record exists and is ENDED =="
forget_group
if start_keep s40.proxy.0.log; then
    stop_proxy
fi
kill_leftovers

echo "== S40: three replicas that ignore SIGTERM; the proxy is killed and started again =="
forget_group
PLOG=s40.proxy.1.log
./tmr_proxy -k "$KEEP" $SERVICE "$WRAP" >"$PLOG" 2>&1 &
PROXY=$!
if wait_until 200 dstat_is mode TRIPLEX; then
    ./counter_client $SERVICE 50 >s40.client.tmp 2>&1 || bad "the first client failed: $(tail -2 s40.client.tmp | tr '\n' ' ')"
    T=$(total_now)
    note_replicas
    echo "-- total=$T; replicas $OLD0 $OLD1 $OLD2 --"
    kill -TERM $OLD0 $OLD1 $OLD2 2>/dev/null
    sleep 0.5
    check "the test's own premise: the replicas ignore SIGTERM ($(alive $OLD0 $OLD1 $OLD2) of 3 still running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
    kill_proxy
    check "after the kill of the proxy the three old replicas are running ($(alive $OLD0 $OLD1 $OLD2))" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 3 ]
    PLOG=s40.proxy.2.log
    ./tmr_proxy -k "$KEEP" $SERVICE "$WRAP" >"$PLOG" 2>&1 &
    PROXY=$!
    if wait_until 200 test -e /dev/name/local/$SERVICE; then
        grep -E '^tmr_proxy: (keep|takeover)' "$PLOG" | sed 's/^/  | /'
        wait_until 50 test ! -e "/proc/$OLD0" -a ! -e "/proc/$OLD1" -a ! -e "/proc/$OLD2"
        check "the take-over stopped the old replicas, which ignore SIGTERM ($(alive $OLD0 $OLD1 $OLD2) of 3 still running)" [ "$(alive $OLD0 $OLD1 $OLD2)" -eq 0 ]
        check "the state was taken over: the total is still $T ($(total_now))" [ "$(total_now)" = "$T" ]
    else
        bad "the second proxy did not take the group over: $(tail -2 "$PLOG" | tr '\n' ' ')"
    fi
else
    bad "the group did not become TRIPLEX: $(tail -2 "$PLOG" | tr '\n' ' ')"
fi

kill -KILL $(dstat replica.0.pid) $(dstat replica.1.pid) $(dstat replica.2.pid) 2>/dev/null
kill -KILL $OLD0 $OLD1 $OLD2 2>/dev/null
kill_proxy
kill_leftovers
rm -f "$WRAP"
finish S40
