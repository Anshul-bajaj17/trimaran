#!/bin/sh
# S28: with our security policy (image/tmr.secpol) pushed, the test checks that the proxy has the type the
# policy names for it, that what it spawns has the replicas' type, and that no process but the proxy
# connects to a replica, whether or not the service links libtmr_replica. PLAN.md 6.14 (decision 44).
#
# The test is root and has no type, as every test is. It looks at each process from outside with pidin
# (its type, its user, its abilities) and tries the connections with policy_probe, started as another user
# (on -u) or with a type (on -T).
#
#   part 1  the counter group: the proxy's type is tmr_proxy_t and each replica's tmr_replica_t, a
#           replacement included; nobody is root; the proxy holds PATHSPACE, PUBLIC_CHANNEL and SPAWN and the
#           policy's two
#           (SETTYPEID and CHANNEL_CONNECT, each for the replicas' type alone), a replica PUBLIC_CHANNEL; the
#           group serves a client that is root and one that is not, and anybody reads the status file
#   part 2  a replica answers only its proxy, for a service that links the library: a process that is not
#           root, and a process with the replicas' own type, must not connect (our policy gives them no
#           right to); root without a type must be refused by the library
#   part 3  the same for a service that does NOT link the library (policy_probe serve), which answers
#           whoever reaches it: the test expects only root without a type to reach it, and such a replica
#           to keep SPAWN. Both are limits of this setup, checked as such
#   part 4  where the two types may attach: a process of the proxy's type under /dev/tmr and at a name and
#           nowhere else; one of the replicas' type at a name and nowhere else
#   part 5  fail closed: a proxy that a launcher starts as a user that is not root and without the type
#           must end before it serves when it could not take the type; with the type (on -T) it serves, started as that user or
#           as root
#
# On a target with no policy in force none of this can be checked, and the test says so and checks only
# that the programs run as S27 says; with S28_NEED_POLICY=1 it fails there instead, which is what the
# mutation test asks for: a planted defect in the policy's code cannot be seen without a policy.
# S28_ONLY=<part>,... runs single parts.
cd "$(dirname "$0")" || exit 2
. ./lib.sh

SVC_UID=990
OTHER_UID=1001
PROXY_TYPE=tmr_proxy_t
REPLICA_TYPE=tmr_replica_t
PROXY_ABLE_N="channel_connect pathspace public_channel settypeid spawn"
PROXY_ABLE_R="channel_connect settypeid"
SVC_ABLE="public_channel"
# What image/tmr.secpol leaves to the replicas' type, and so what a replica that does not drop anything itself is left with
BASE_ABLE="fork map_fixed pathspace pgrp prot_exec prot_write_and_exec public_channel rconstraint runstate_burst sigev_thread spawn untrusted_exec"

only() {
    [ -z "${S28_ONLY:-}" ] && return 0
    case ",$S28_ONLY," in *",$1,"*) return 0 ;; esac
    return 1
}

# expect_type <pid> <what> <type>
expect_type() {
    et_got=$(type_of "$1")
    if [ "$et_got" = "$3" ]; then
        ok "$2 (pid $1) has the type $3"
    else
        bad "$2 (pid $1) has the type '$et_got', expected $3"
    fi
}

# abilities <pid>: sets ABLE_N and ABLE_R as S27 does
abilities() {
    pidin -p "$1" abilities >s28.able.tmp 2>/dev/null
    ABLE_N=$(sed 1,2d s28.able.tmp | awk '$2 ~ /^.N/ { print $1 }' | sort | tr '\n' ' ' | sed 's/ $//')
    ABLE_R=$(sed 1,2d s28.able.tmp | awk '$2 ~ /^R/ { print $1 }' | sort | tr '\n' ' ' | sed 's/ $//')
    [ "$(sed 1,2d s28.able.tmp | wc -l)" -gt 20 ]
}

# expect_able <pid> <what> <as not root> <as root>
expect_able() {
    if ! abilities "$1"; then
        bad "$2 (pid $1): pidin says nothing about its abilities"
        return
    fi
    if [ "$ABLE_N" = "$3" ] && [ "$ABLE_R" = "$4" ]; then
        ok "$2 (pid $1) holds these abilities and no other: $ABLE_N${4:+; as root it would hold: $ABLE_R}"
    else
        bad "$2 (pid $1): abilities as a user that is not root: '$ABLE_N', expected '$3'; as root: '$ABLE_R', expected '$4'"
    fi
}

# probe <expected line without the "policy_probe: " prefix> <description> <command...>
probe() {
    pr_want=$1
    pr_desc=$2
    shift 2
    pr_got=$(bounded 100 "$@" 2>&1 | head -1)
    if [ "$pr_got" = "policy_probe: $pr_want" ]; then
        ok "$pr_desc: $pr_want"
    else
        bad "$pr_desc: '$pr_got', expected 'policy_probe: $pr_want'"
    fi
}

uid_of() {
    pidin -p "$1" users 2>/dev/null | sed -n 2p | awk '{ print $3 " " $5 " " $7 }'
}

if ! policy_in_force && [ -n "${S28_NEED_POLICY:-}" ]; then
    echo "== S28: no security policy is in force on this target, and this run needs one =="
    bad "no security policy is in force on this target ($(./policy_probe id 2>&1)); build the image with scripts/image.sh"
    finish S28
fi
if ! policy_in_force; then
    echo "== S28: no security policy is in force on this target =="
    echo "   $(./policy_probe id 2>&1)"
    echo "   The image was built without one (scripts/image.sh --no-policy, or an image from before the policy)."
    echo "   What the policy adds cannot be checked here. Checked instead: the programs run, without a type,"
    echo "   as they do without a policy (S27 holds the rest)."
    start_proxy s28.proxy.0.log || finish S28
    expect_type "$PROXY" "the proxy" "-"
    expect_type "$(dstat replica.0.pid)" "the replica of slot 0" "-"
    check "the proxy is not root (uid, euid, suid: $(uid_of "$PROXY"))" [ "$(uid_of "$PROXY")" = "$SVC_UID $SVC_UID $SVC_UID" ]
    ./counter_client $SERVICE 100 >s28.client.0.log 2>&1
    check "a client of 100 requests: every answer right" grep -q ' wrong=0 errors=0$' s28.client.0.log
    stop_proxy
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    finish S28
fi
echo "== S28: a security policy is in force: $(./policy_probe id 2>&1) =="

if only 1; then
    echo "== S28 part 1: the types, the users and the abilities of a group =="
    start_proxy s28.proxy.1.log || finish S28
    echo "-- pidin: pid, type, name --"
    pidin -f a_n 2>/dev/null | grep -E 'tmr_proxy|counter_svc' | sed 's/^/  | /'
    expect_type "$PROXY" "the proxy" $PROXY_TYPE
    check "the proxy is not root (uid, euid, suid: $(uid_of "$PROXY"))" [ "$(uid_of "$PROXY")" = "$SVC_UID $SVC_UID $SVC_UID" ]
    expect_able "$PROXY" "the proxy" "$PROXY_ABLE_N" "$PROXY_ABLE_R"
    echo "-- pidin abilities of the proxy, those it holds --"
    pidin -p "$PROXY" abilities 2>/dev/null | sed 1,2d | awk '$2 !~ /^--/' | sed 's/^/  | /'
    for S in 0 1 2; do
        R=$(dstat replica.$S.pid)
        expect_type "$R" "the replica of slot $S" $REPLICA_TYPE
        check "the replica of slot $S is not root (uid, euid, suid: $(uid_of "$R"))" [ "$(uid_of "$R")" = "$SVC_UID $SVC_UID $SVC_UID" ]
        expect_able "$R" "the replica of slot $S" "$SVC_ABLE" ""
    done
    ./counter_client $SERVICE 300 >s28.client.1.log 2>&1
    check "a client that is root, 300 requests: every answer right" grep -q ' wrong=0 errors=0$' s28.client.1.log
    on -u $OTHER_UID ./counter_client -s $SERVICE 300 >s28.client.2.log 2>&1
    check "a client that is not root (uid $OTHER_UID), 300 requests: every answer right" grep -q ' wrong=0 errors=0$' s28.client.2.log
    check "a user that is not root reads the status file" sh -c "on -u $OTHER_UID cat $STATUS | grep -q '^mode=TRIPLEX'"
    OLD=$(dstat replica.1.pid)
    kill -KILL "$OLD"
    wait_until 100 dstat_is resyncs_completed 1 || bad "the killed replica was not replaced and given the state (mode=$(dstat mode))"
    expect_dstat mode TRIPLEX
    NEW=$(dstat replica.1.pid)
    check "slot 1 has a new process (pid $NEW, was $OLD)" [ "$NEW" != "$OLD" ]
    expect_type "$NEW" "the new replica of slot 1" $REPLICA_TYPE
    expect_able "$NEW" "the new replica of slot 1" "$SVC_ABLE" ""
    ./counter_client -s $SERVICE 300 >s28.client.3.log 2>&1
    check "a third client of 300 requests: every answer right" grep -q ' wrong=0 errors=0$' s28.client.3.log
    stop_proxy
    check "the proxy stopped with exit status 0 (it was $PROXY_RC)" [ "$PROXY_RC" -eq 0 ]
    expect_stat faults_masked 1
    expect_stat resyncs_completed 1
    kill_leftovers
fi

if only 2; then
    echo "== S28 part 2: a replica answers only its proxy; a service that links the library =="
    start_proxy s28.proxy.2.log || finish S28
    RNAME=$SERVICE.r0.g1
    check "the replica of slot 0 has attached the name $RNAME" test -e /dev/name/local/$RNAME
    expect_type "$(dstat replica.0.pid)" "the replica of slot 0" $REPLICA_TYPE
    probe "$RNAME: refused at the connection: Operation not permitted" "a process that is not root (uid $OTHER_UID) opens a replica's name" \
        on -u $OTHER_UID ./policy_probe nopen $RNAME
    probe "$RNAME: refused at the connection: Operation not permitted" "the services' own user (uid $SVC_UID) opens a replica's name" \
        on -u $SVC_UID ./policy_probe nopen $RNAME
    probe "$RNAME: refused at the connection: Operation not permitted" "a process with the replicas' own type opens a replica's name" \
        on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe nopen $RNAME
    probe "$RNAME: connected; the message was refused: Operation not permitted" \
        "root without a type opens a replica's name: the library refuses" \
        ./policy_probe nopen $RNAME
    probe "$RNAME: connected; the message was refused: Operation not permitted" \
        "a process with the proxy's type that is not this replica's proxy: it connects, and the library refuses" \
        on -u $SVC_UID -T $PROXY_TYPE ./policy_probe nopen $RNAME
    ./counter_client -s $SERVICE 100 >s28.client.4.log 2>&1
    check "the group still answers a client, every answer right" grep -q ' wrong=0 errors=0$' s28.client.4.log
    expect_dstat faults_detected 0
    stop_proxy
    kill_leftovers
fi

if only 3; then
    echo "== S28 part 3: a replica answers only its proxy; a service that does NOT link the library =="
    SERVICE=nolib.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=s28.proxy.3.log
    ./tmr_proxy -r stateless $SERVICE ./policy_probe serve >"$PLOG" 2>&1 &
    PROXY=$!
    if wait_until 100 test -e /dev/name/local/$SERVICE; then
        RNAME=$SERVICE.r0.g1
        R=$(dstat replica.0.pid)
        expect_type "$R" "the replica of slot 0, a program that knows nothing of the proxy" $REPLICA_TYPE
        probe "$SERVICE: connected; answer=42" "a client that is not root, through the proxy" on -u $OTHER_UID ./policy_probe nopen $SERVICE
        probe "$RNAME: refused at the connection: Operation not permitted" "a process that is not root (uid $OTHER_UID) opens the replica's name" \
            on -u $OTHER_UID ./policy_probe nopen $RNAME
        probe "$RNAME: refused at the connection: Operation not permitted" "the services' own user (uid $SVC_UID) opens the replica's name" \
            on -u $SVC_UID ./policy_probe nopen $RNAME
        probe "$RNAME: refused at the connection: Operation not permitted" "a process with the replicas' own type opens the replica's name" \
            on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe nopen $RNAME
        echo "-- the limits that are left, stated by a check each --"
        probe "$RNAME: connected; answer=42" "LIMIT: our policy does not keep root without a type from the replica, and nothing in the service refuses it" \
            ./policy_probe nopen $RNAME
        check "the replica is not root (uid, euid, suid: $(uid_of "$R"))" [ "$(uid_of "$R")" = "$SVC_UID $SVC_UID $SVC_UID" ]
        expect_able "$R" "LIMIT: the replica, which denies itself nothing, keeps every ability our policy allows its type, spawn among them" "$BASE_ABLE" "$BASE_ABLE"
        expect_dstat faults_detected 0
        kill -TERM "$PROXY"
        wait "$PROXY"
    else
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
    fi
    SERVICE=counter
    STATUS=/dev/tmr/$SERVICE/status
    kill_leftovers
    slay -f -Q -s SIGKILL policy_probe >/dev/null 2>&1
fi

if only 4; then
    echo "== S28 part 4: where a process of each type may attach =="
    kill_leftovers
    probe "/dev/tmr/s28/x: attached" "the proxy's type, under /dev/tmr" on -u $SVC_UID -T $PROXY_TYPE ./policy_probe attach /dev/tmr/s28/x
    probe "/dev/s28_elsewhere: not attached: Permission denied" "the proxy's type, elsewhere" \
        on -u $SVC_UID -T $PROXY_TYPE ./policy_probe attach /dev/s28_elsewhere
    probe "/dev/tmr/s28/x: not attached: Permission denied" "the replicas' type, under /dev/tmr" \
        on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe attach /dev/tmr/s28/x
    probe "/dev/s28_elsewhere: not attached: Permission denied" "the replicas' type, elsewhere" \
        on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe attach /dev/s28_elsewhere
    probe "/dev/name/local/s28.name: attached" "the replicas' type, at a name" on -u $SVC_UID -T $REPLICA_TYPE ./policy_probe attach /dev/name/local/s28.name
fi

if only 5; then
    echo "== S28 part 5: fail closed without the type; a launcher that gives it =="
    kill_leftovers
    on -u $SVC_UID -A nonroot,allow,pathspace ./tmr_proxy $SERVICE ./counter_svc >s28.proxy.5a.log 2>&1 &
    P=$!
    i=0
    while running "$P" && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    if running "$P"; then
        bad "started as uid $SVC_UID without the type: the proxy is still running after 10 s"
        echo "-- pidin: pid, type, name --"
        pidin -f a_n 2>/dev/null | grep -E 'tmr_proxy|counter_svc' | sed 's/^/  | /'
    else
        wait "$P"
        RC=$?
        check "started as uid $SVC_UID without the type: the proxy ended by itself with a status that is not 0 (it was $RC)" [ "$RC" -ne 0 ]
        check "and says that it could not take the policy's type" grep -q "fatal: .*the security policy's type for the proxy (tmr_proxy_t) could not be taken" s28.proxy.5a.log
    fi
    kill_leftovers
    check "no name, no status file and no replica are left" sh -c "! test -e /dev/name/local/$SERVICE && ! test -e $STATUS && ! pidin -P counter_svc -F %a 2>/dev/null | grep -q '[0-9]'"
    for HOW in "-u $SVC_UID -T $PROXY_TYPE" "-T $PROXY_TYPE"; do
        PLOG=s28.proxy.5b.log
        on $HOW ./tmr_proxy $SERVICE ./counter_svc >"$PLOG" 2>&1 &
        if wait_until 100 test -e /dev/name/local/$SERVICE; then
            pidin -P tmr_proxy -F "%a" >s28.pp.tmp 2>/dev/null
            PROXY=$(sed -n 2p s28.pp.tmp | tr -d ' ')
            expect_type "$PROXY" "the proxy started by 'on $HOW'" $PROXY_TYPE
            check "it is not root (uid, euid, suid: $(uid_of "$PROXY"))" [ "$(uid_of "$PROXY")" = "$SVC_UID $SVC_UID $SVC_UID" ]
            expect_able "$PROXY" "that proxy" "$PROXY_ABLE_N" "$PROXY_ABLE_R"
            expect_type "$(dstat replica.2.pid)" "its replica of slot 2" $REPLICA_TYPE
            expect_able "$(dstat replica.2.pid)" "its replica of slot 2" "$SVC_ABLE" ""
            ./counter_client $SERVICE 100 >s28.client.5.log 2>&1
            check "a client of 100 requests: every answer right" grep -q ' wrong=0 errors=0$' s28.client.5.log
            kill -TERM "$PROXY"
            wait_until 50 test ! -e "/proc/$PROXY" || bad "the proxy did not stop"
        else
            bad "started by 'on $HOW': the name was not attached"
            cat "$PLOG"
        fi
        kill_leftovers
    done
fi

finish S28
