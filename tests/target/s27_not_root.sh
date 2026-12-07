#!/bin/sh
# S27: the proxy, its replicas and the demo services do not run as root, hold only the abilities they need,
# and fail closed when one of those is missing. PLAN.md 6.13 (decision 43), 14.2.
#
# The test itself is root, as every test is: it starts the programs the way every other test and both
# demos start them, and looks at each process from outside, with pidin: its user and group ids
# ("pidin users") and its abilities ("pidin abilities": R for root, N for a user that is not root).
#
#   part 1  the counter group: the proxy and its three replicas run as the service user, none of their ids
#           is 0 and root is not among their groups; the group serves, replaces a killed replica and gives
#           it the state; the proxy holds PATHSPACE, PUBLIC_CHANNEL, SPAWN, PROT_EXEC and MAP_FIXED and a
#           replica PUBLIC_CHANNEL, and nothing else, for root or for others
#   part 2  what that user may do to the group: the status file is read by anybody; the ctl file is to take a
#           command from root and from nobody else, the service's own user included; a third user's kill of
#           the proxy or of a replica is to fail
#   part 3  -u <uid>:<gid> chooses the user; -u 0 is refused, and so is a supervisor priority above 63
#           (the proxy keeps no PRIORITY ability)
#   part 4  the demo services, in each configuration the demos run them in: behind the proxy, alone, and
#           under the demos' restarter
#   part 5  an ability left out (TMR_TEST_WITHOUT) must make the matching feature fail closed: without
#           PATHSPACE the proxy must end with no status and no ctl file and start nothing; without
#           PUBLIC_CHANNEL it must end without a channel and start nothing; without SPAWN, PROT_EXEC or
#           MAP_FIXED it must start no replica, so the group does not form and the service name is never
#           attached; a service that is started alone without PUBLIC_CHANNEL must not come up
#   part 6  a proxy that a launcher starts as a user that is not root: with PATHSPACE given by the
#           launcher it serves; without it, it fails closed
#   part 7  the demos' clients, lander_sim and pump_sim, run as a user of their own that is neither root nor
#           the services' user, with no ability at all; that user cannot write to the ctl file and cannot
#           signal the proxy or a replica; the lander still lands and the pump still delivers
#
# S27_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh
[ -f ./single_dose.sh ] && . ./single_dose.sh

SVC_UID=990        # the user the programs take when they are started as root: TMR_DEFAULT_UID
SVC_GID=990
OTHER_UID=1001     # user1 of the image: a third user
CLIENT_UID=991     # the user lander_sim and pump_sim take when they are started as root: TMR_CLIENT_UID
CLIENT_GID=991
PROXY_ABLE="map_fixed pathspace prot_exec public_channel spawn"
PROXY_ABLE_ROOT=""
SVC_ABLE="public_channel"
# With the security policy of image/tmr.secpol in force (PLAN.md 6.14; S28 is its test) the proxy has a type.
# The proxy then does not keep PROT_EXEC and MAP_FIXED (src/common/privilege.c), and it holds two abilities
# of the policy's, each for the replicas' type alone and for root as well.
POLICY=0
if policy_in_force; then
    POLICY=1
    PROXY_ABLE="channel_connect pathspace public_channel settypeid spawn"
    PROXY_ABLE_ROOT="channel_connect settypeid"
fi

only() {
    [ -z "${S27_ONLY:-}" ] && return 0
    case ",$S27_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

# ids_of <pid>: sets IDS to "uid gid euid egid suid sgid" and GROUPS_OF to the group list, as pidin says
ids_of() {
    IDS=
    GROUPS_OF=
    pidin -p "$1" users >s27.ids.tmp 2>/dev/null
    set -- $(sed -n 2p s27.ids.tmp)
    [ $# -ge 8 ] || return 1
    IDS="$3 $4 $5 $6 $7 $8"
    shift 8
    GROUPS_OF="$*"
    return 0
}

# expect_user <pid> <what> [uid gid]: every id of the process is that user's and that group's, and the
# process has no other group
expect_user() {
    eu_uid=${3:-$SVC_UID}
    eu_gid=${4:-$SVC_GID}
    if ! ids_of "$1"; then
        bad "$2 (pid $1): pidin says nothing about its user"
        return
    fi
    if [ "$IDS" = "$eu_uid $eu_gid $eu_uid $eu_gid $eu_uid $eu_gid" ] && [ "$GROUPS_OF" = "$eu_gid" ]; then
        ok "$2 (pid $1) runs as uid $eu_uid, gid $eu_gid: real, effective and saved ids, and its only group"
    else
        bad "$2 (pid $1): uid gid euid egid suid sgid = $IDS, groups = $GROUPS_OF; expected $eu_uid and $eu_gid throughout"
    fi
}

# abilities_of <pid>: sets ABLE_N to the abilities the process has as a user that is not root and ABLE_R to
# those it would have as root, each sorted, from pidin
abilities_of() {
    pidin -p "$1" abilities >s27.able.tmp 2>/dev/null
    ABLE_N=$(sed 1,2d s27.able.tmp | awk '$NF ~ /^.N/ { print $1 }' | sort | tr '\n' ' ' | sed 's/ $//')
    ABLE_R=$(sed 1,2d s27.able.tmp | awk '$NF ~ /^R/ { print $1 }' | sort | tr '\n' ' ' | sed 's/ $//')
    [ "$(sed 1,2d s27.able.tmp | wc -l)" -gt 20 ]
}

# expect_abilities <pid> <what> <list> [<list as root>]: the process holds exactly those, and as root none
# but those of the second list
expect_abilities() {
    ea_root=${4:-}
    if ! abilities_of "$1"; then
        bad "$2 (pid $1): pidin says nothing about its abilities"
        return
    fi
    if [ "$ABLE_N" = "$3" ] && [ "$ABLE_R" = "$ea_root" ]; then
        ok "$2 (pid $1) holds these abilities and no other: $ABLE_N${ea_root:+; as root it would hold: $ABLE_R}"
    else
        bad "$2 (pid $1): abilities as a user that is not root: '$ABLE_N', expected '$3'; as root: '$ABLE_R', expected ${ea_root:-none}"
    fi
}

expect_group_not_root() {
    expect_user "$PROXY" "the proxy" "$@"
    for S in 0 1 2; do
        expect_user "$(dstat replica.$S.pid)" "the replica of slot $S" "$@"
    done
}

# must_refuse <what>: a program that was started in the background as $P must end by itself, with a status
# that is not 0
must_refuse() {
    mr_i=0
    while running "$P" && [ "$mr_i" -lt 150 ]; do
        sleep 0.1
        mr_i=$((mr_i + 1))
    done
    if running "$P"; then
        bad "$1: the program is still running after 15 s"
        kill -KILL "$P" 2>/dev/null
        wait "$P" 2>/dev/null
        return
    fi
    wait "$P"
    mr_rc=$?
    check "$1: the program ended by itself with a status that is not 0 (it was $mr_rc)" [ "$mr_rc" -ne 0 ]
}

nothing_left() {
    svc_look
    check "$1: no counter_svc process is left ($SVC_N seen)" [ "$SVC_N" -eq 0 ]
    check "$1: the service name does not exist" [ ! -e /dev/name/local/$SERVICE ]
    check "$1: the status device does not exist" [ ! -e /dev/tmr/$SERVICE/status ]
}

kill_leftovers
CTL=/dev/tmr/$SERVICE/ctl

if only 1; then
    echo "== S27 part 1: the counter group does not run as root =="
    start_proxy s27.proxy.1.log || finish S27
    echo "-- pidin users --"
    pidin -P tmr_proxy users 2>&1 | sed 's/^/  | /'
    pidin -P counter_svc users 2>&1 | sed 's/^/  | /'
    expect_group_not_root
    expect_abilities "$PROXY" "the proxy" "$PROXY_ABLE" "$PROXY_ABLE_ROOT"
    for S in 0 1 2; do
        expect_abilities "$(dstat replica.$S.pid)" "the replica of slot $S" "$SVC_ABLE"
    done
    ./counter_client $SERVICE 300 >s27.client.1.log 2>&1
    check "a client of 300 requests: every answer right" grep -q ' wrong=0 errors=0$' s27.client.1.log
    OLD=$(dstat replica.1.pid)
    kill -KILL "$OLD"
    wait_until 100 dstat_is resyncs_completed 1 || bad "the killed replica was not replaced and given the state (mode=$(dstat mode))"
    expect_dstat mode TRIPLEX
    NEW=$(dstat replica.1.pid)
    check "slot 1 has a new process (pid $NEW, was $OLD)" [ "$NEW" != "$OLD" ]
    expect_user "$NEW" "the new replica of slot 1"
    expect_abilities "$NEW" "the new replica of slot 1" "$SVC_ABLE"
    ./counter_client -s $SERVICE 300 >s27.client.2.log 2>&1
    check "a second client of 300 requests: every answer right" grep -q ' wrong=0 errors=0$' s27.client.2.log
    stop_proxy
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    expect_stat faults_masked 1
    expect_stat resyncs_completed 1
    nothing_left "after the proxy was stopped"
fi

if only 2; then
    echo "== S27 part 2: what other users may do to the group =="
    start_proxy s27.proxy.2.log || finish S27
    ls -ln /dev/tmr/$SERVICE/ | sed 's/^/  | /'
    check "the ctl file belongs to root and is write-only for its owner" sh -c "ls -ln $CTL | grep -Eq '^--w------- +[0-9]+ +0 +0 '"
    check "a third user reads the status file" sh -c "on -u $OTHER_UID cat $STATUS | grep -q '^mode=TRIPLEX'"
    check "the service's own user reads the status file" sh -c "on -u $SVC_UID cat $STATUS | grep -q '^mode=TRIPLEX'"
    if on -u $SVC_UID sh -c "echo 'restart 0' >$CTL" 2>s27.ctl.svc.err; then
        bad "the service's own user wrote a command to the ctl file"
    else
        ok "the service's own user's write to the ctl file failed"
    fi
    if on -u $OTHER_UID sh -c "echo 'restart 0' >$CTL" 2>s27.ctl.other.err; then
        bad "a third user wrote a command to the ctl file"
    else
        ok "a third user's write to the ctl file failed"
    fi
    sleep 0.3
    expect_dstat ctl_accepted 0
    expect_dstat operator_restarts 0
    R0=$(dstat replica.0.pid)
    if on -u $OTHER_UID kill -TERM "$PROXY" 2>/dev/null || on -u $OTHER_UID kill -KILL "$R0" 2>/dev/null; then
        bad "a third user's signal to the proxy or to a replica was accepted"
    else
        ok "a third user's kill of the proxy and of a replica failed"
    fi
    sleep 0.3
    check "the proxy and that replica are still running" sh -c "[ -e /proc/$PROXY ] && [ -e /proc/$R0 ]"
    echo "restart 0" >$CTL || bad "root could not write to the ctl file"
    wait_until 100 dstat_is resyncs_completed 1 || bad "root's restart 0 was not carried out (mode=$(dstat mode))"
    expect_dstat ctl_accepted 1
    expect_dstat operator_restarts 1
    expect_user "$(dstat replica.0.pid)" "the replica root's command started"
    stop_proxy
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
fi

if only 3; then
    echo "== S27 part 3: -u chooses the user; root and a priority above 63 are refused =="
    if start_proxy s27.proxy.3.log -u 1002:1003; then
        expect_group_not_root 1002 1003
        ./counter_client $SERVICE 50 >s27.client.3.log 2>&1
        check "a client of 50 requests: every answer right" grep -q ' wrong=0 errors=0$' s27.client.3.log
        stop_proxy
    fi
    kill_leftovers
    for OPT in "-u 0" "-u 0:990" "-u 990:0" "-u root" "-P 64"; do
        ./tmr_proxy $OPT $SERVICE ./counter_svc >s27.proxy.3r.log 2>&1 &
        P=$!
        must_refuse "tmr_proxy $OPT"
        check "tmr_proxy $OPT: no replica was started" sh -c "! grep -q 'starting: slot' s27.proxy.3r.log"
        sed 's/^/  | /' s27.proxy.3r.log | head -2
        kill_leftovers
        nothing_left "tmr_proxy $OPT"
    done
fi

if only 4; then
    echo "== S27 part 4: the demo services =="
    for D in guidance dose; do
        kill_leftovers
        if [ $D = guidance ]; then
            start_guidance s27.proxy.4g.log || finish S27
            ./guidance_svc -B guidance.bare >s27.bare.4.log 2>&1 &
            BARE=$!
            single_guidance_start s27.single.4.log
            wait_until 50 test -e /dev/name/local/guidance.single || bad "guidance_svc did not come up under the restarter"
            UNDER_RESTARTER=$(sed -n 's/^guidance_svc: guidance\.single started pid=//p' s27.single.4.log | tail -1)
        else
            SERVICE=dose.tmr
            STATUS=/dev/tmr/$SERVICE/status
            PLOG=s27.proxy.4d.log
            ./tmr_proxy $SERVICE ./dose_svc >"$PLOG" 2>&1 &
            PROXY=$!
            wait_until 100 test -e /dev/name/local/$SERVICE || { bad "tmr_proxy did not attach the name $SERVICE"; finish S27; }
            ./dose_svc -B dose.bare >s27.bare.4.log 2>&1 &
            BARE=$!
            single_dose_start s27.single.4.log
            wait_until 50 test -e /dev/name/local/dose.single || bad "dose_svc did not come up under the restarter"
            UNDER_RESTARTER=$(sed -n 's/^dose_svc: dose\.single started pid=\([0-9]*\).*/\1/p' s27.single.4.log | tail -1)
        fi
        wait_until 50 test -e /dev/name/local/$D.bare || bad "${D}_svc did not come up alone"
        expect_user "$PROXY" "$D: the proxy"
        expect_abilities "$PROXY" "$D: the proxy" "$PROXY_ABLE" "$PROXY_ABLE_ROOT"
        for S in 0 1 2; do
            expect_user "$(dstat replica.$S.pid)" "$D: the replica of slot $S"
            expect_abilities "$(dstat replica.$S.pid)" "$D: the replica of slot $S" "$SVC_ABLE"
        done
        expect_user "$BARE" "$D: the service that runs alone"
        expect_abilities "$BARE" "$D: the service that runs alone" "$SVC_ABLE"
        expect_user "${UNDER_RESTARTER:-0}" "$D: the service under the restarter"
        expect_abilities "${UNDER_RESTARTER:-0}" "$D: the service under the restarter" "$SVC_ABLE"
        if [ $D = guidance ]; then
            single_guidance_stop
        else
            single_dose_stop
        fi
        kill -KILL "$BARE" 2>/dev/null
        stop_proxy
        check "$D: the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    done
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
fi

if only 5; then
    echo "== S27 part 5: an ability left out makes the matching feature fail closed =="
    kill_leftovers
    for A in pathspace public_channel; do
        TMR_TEST_WITHOUT=$A ./tmr_proxy $SERVICE ./counter_svc >s27.proxy.5.$A.log 2>&1 &
        P=$!
        must_refuse "the proxy without $A"
        grep -E 'fatal|without' s27.proxy.5.$A.log | head -3 | sed 's/^/  | /'
        if [ $A = pathspace ]; then
            check "without pathspace: the proxy says that it could not attach its status file" \
                grep -q 'fatal: status device: resmgr_attach(/dev/tmr/counter/status): Operation not permitted' s27.proxy.5.$A.log
        else
            check "without public_channel: the proxy says that it could not create its channel" \
                grep -q 'fatal: ChannelCreate: Operation not permitted' s27.proxy.5.$A.log
        fi
        check "without $A: no replica was started" sh -c "! grep -q 'starting: slot' s27.proxy.5.$A.log"
        kill_leftovers
        nothing_left "without $A"
    done
    NEEDED_TO_START="spawn prot_exec map_fixed"
    if [ $POLICY -eq 1 ]; then
        echo "-- a security policy is in force: the proxy has a type, and tmr_drop_root() keeps neither prot_exec"
        echo "   nor map_fixed for a process with a type (part 1), so this part leaves out spawn alone --"
        NEEDED_TO_START="spawn"
    fi
    for A in $NEEDED_TO_START; do
        TMR_TEST_WITHOUT=$A ./tmr_proxy -n 2 $SERVICE ./counter_svc >s27.proxy.5.$A.log 2>&1 &
        P=$!
        must_refuse "the proxy without $A"
        grep -E 'cannot start|cannot form|without' s27.proxy.5.$A.log | head -3 | sed 's/^/  | /'
        check "without $A: no replica could be started" grep -q 'cannot start ./counter_svc: Operation not permitted' s27.proxy.5.$A.log
        check "without $A: every start failed at the spawn (6 of them, 2 for each slot)" \
            [ "$(grep -c 'start failed: .* pid=0 kind=spawn_error' s27.proxy.5.$A.log)" -ge 4 ]
        check "without $A: the proxy says the group cannot form" grep -q 'the group cannot form' s27.proxy.5.$A.log
        check "without $A: the proxy never served" sh -c "! grep -q '^tmr_proxy: serving ' s27.proxy.5.$A.log"
        kill_leftovers
        nothing_left "without $A"
    done
    TMR_TEST_WITHOUT=public_channel ./counter_svc -B lone.r0.g1 >s27.svc.5.log 2>&1 &
    P=$!
    must_refuse "a service without public_channel"
    head -2 s27.svc.5.log | sed 's/^/  | /'
    kill_leftovers
    check "a service without public_channel: its name does not exist" [ ! -e /dev/name/local/lone.r0.g1 ]
fi

if only 6; then
    echo "== S27 part 6: a proxy that is started as a user that is not root =="
    kill_leftovers
  if [ $POLICY -eq 1 ]; then
    echo "-- a security policy is in force: our policy expects a launcher to give the proxy its type (on -T tmr_proxy_t)."
    echo "   S28 part 5 is this part's test on such an image: without"
    echo "   the type the proxy ends before it serves, with it it serves. Checked here: the first of the two --"
    on -u $SVC_UID -A nonroot,allow,pathspace ./tmr_proxy $SERVICE ./counter_svc >s27.proxy.6p.log 2>&1 &
    P=$!
    must_refuse "started as uid $SVC_UID with PATHSPACE given and no type"
    kill_leftovers
    nothing_left "started as uid $SVC_UID without the policy's type"
  else
    on -u $SVC_UID ./tmr_proxy $SERVICE ./counter_svc >s27.proxy.6a.log 2>&1 &
    P=$!
    must_refuse "started as uid $SVC_UID with what such a user has by default"
    check "the proxy says that it could not attach its status file" \
        grep -q 'fatal: status device: resmgr_attach(/dev/tmr/counter/status): Operation not permitted' s27.proxy.6a.log
    kill_leftovers
    nothing_left "started as uid $SVC_UID without PATHSPACE"
    PLOG=s27.proxy.6b.log
    on -u $SVC_UID -A nonroot,allow,pathspace ./tmr_proxy $SERVICE ./counter_svc >"$PLOG" 2>&1 &
    wait_until 100 test -e /dev/name/local/$SERVICE || bad "started as uid $SVC_UID with PATHSPACE given: the name was not attached"
    pidin -P tmr_proxy -F "%a" >s27.pp.tmp 2>/dev/null
    PROXY=$(sed -n 2p s27.pp.tmp | tr -d ' ')
    if [ -n "$PROXY" ]; then
        ids_of "$PROXY"
        check "the proxy (pid $PROXY) runs as uid $SVC_UID (uid gid euid egid suid sgid = $IDS)" \
            sh -c "set -- $IDS; [ \"\$1\" = $SVC_UID ] && [ \"\$3\" = $SVC_UID ] && [ \"\$5\" = $SVC_UID ]"
        expect_abilities "$PROXY" "the proxy the launcher started" "$PROXY_ABLE" "$PROXY_ABLE_ROOT"
        for S in 0 1 2; do
            expect_abilities "$(dstat replica.$S.pid)" "its replica of slot $S" "$SVC_ABLE"
        done
        ./counter_client $SERVICE 100 >s27.client.6.log 2>&1
        check "a client of 100 requests: every answer right" grep -q ' wrong=0 errors=0$' s27.client.6.log
        kill -TERM "$PROXY"
        wait_until 50 test ! -e "/proc/$PROXY" || bad "the proxy did not stop"
    else
        bad "the proxy the launcher started was not found"
    fi
    nothing_left "after the launcher's proxy was stopped"
  fi
fi

if only 7; then
    echo "== S27 part 7: the demos' clients have a user of their own, and that user cannot command the group =="
    for D in lander pump; do
        kill_leftovers
        if [ $D = lander ]; then
            start_guidance s27.proxy.7l.log || finish S27
            ./lander_sim -p 20 $SERVICE >s27.client.7.$D.log 2>&1 &
        else
            SERVICE=dose.tmr
            STATUS=/dev/tmr/$SERVICE/status
            PLOG=s27.proxy.7p.log
            ./tmr_proxy $SERVICE ./dose_svc >"$PLOG" 2>&1 &
            PROXY=$!
            wait_until 100 test -e /dev/name/local/$SERVICE || { bad "tmr_proxy did not attach the name $SERVICE"; finish S27; }
            ./pump_sim -p 20 $SERVICE >s27.client.7.$D.log 2>&1 &
        fi
        CLIENT=$!
        sleep 1
        expect_user "$CLIENT" "${D}_sim" $CLIENT_UID $CLIENT_GID
        expect_abilities "$CLIENT" "${D}_sim" ""
        CTL7=/dev/tmr/$SERVICE/ctl
        if on -u $CLIENT_UID sh -c "echo 'restart 0' >$CTL7" 2>s27.ctl.client.err; then
            bad "$D: the client's user wrote a command to the ctl file"
        else
            ok "$D: the client's user's write to the ctl file failed"
        fi
        R0=$(dstat replica.0.pid)
        if on -u $CLIENT_UID kill -TERM "$PROXY" 2>/dev/null || on -u $CLIENT_UID kill -KILL "$R0" 2>/dev/null; then
            bad "$D: a signal of the client's user to the proxy or to a replica was accepted"
        else
            ok "$D: the client's user's kill of the proxy and of a replica failed"
        fi
        wait_client "$CLIENT" 600
        grep "^${D}_sim: service=" s27.client.7.$D.log | cut -c1-150 | sed 's/^/  | /'
        if [ $D = lander ]; then
            check "the lander landed with no wrong answer and none refused" \
                grep -q '^lander_sim: service=.* outcome=LANDED .* wrong=0 refused=0 ' s27.client.7.$D.log
        else
            check "the pump delivered as prescribed with no wrong answer and none refused" \
                grep -q '^pump_sim: service=.* outcome=DELIVERED_AS_PRESCRIBED .* wrong=0 refused=0 ' s27.client.7.$D.log
        fi
        expect_dstat ctl_accepted 0
        expect_dstat faults_detected 0
        expect_dstat mode TRIPLEX
        stop_proxy
        check "$D: the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    done
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
fi

finish S27
