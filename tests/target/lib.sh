# Shared helpers for the on-target scenario tests (PLAN.md section 7.2).
# Sourced by the sNN_*.sh scripts, which run on the QNX target in the
# directory that holds the programs. Each script prints "<id> PASS" or
# "<id> FAIL" as its last line and exits 0 on PASS.
#
# Evidence is counts and pass/fail. Pauses in here only give a fault time to
# land where the test wants it; nothing is timed.
#
# Every script has a time limit (limit.sh), so a test that stalls fails.

. ./limit.sh

SERVICE=counter
fail=0
PROXY=
PROXY_RC=
PLOG=proxy.log
STATS=

ok()  { echo "  ok:   $*"; }
bad() { echo "  FAIL: $*"; fail=1; }

# check <description> <command...>: ok if the command succeeds
check() {
    check_desc=$1
    shift
    if "$@" >/dev/null 2>&1; then
        ok "$check_desc"
    else
        bad "$check_desc"
    fi
}

# wait_until <tenths of a second> <command...>: true as soon as the command succeeds
wait_until() {
    wu_limit=$1
    shift
    wu_i=0
    while [ "$wu_i" -lt "$wu_limit" ]; do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.1
        wu_i=$((wu_i + 1))
    done
    return 1
}

# running <pid>: true while /proc/<pid> exists; the tests take that to mean the process has not ended.
#
# running() starts no pipeline and no $(...); it is a plain test of /proc/<pid>.
running() {
    [ -e "/proc/$1" ]
}

# bounded <tenths of a second> <command...>: runs the command and gives its exit status. If it has not
# ended by then it is killed and the status is 124. For a client whose request must be answered or
# refused: if a defect has made the proxy stop taking requests, the test is to fail, not to wait for ever.
bounded() {
    bd_limit=$1
    shift
    "$@" &
    bd_pid=$!
    bd_i=0
    while running "$bd_pid"; do
        if [ "$bd_i" -ge "$bd_limit" ]; then
            kill -KILL "$bd_pid" 2>/dev/null
            wait "$bd_pid" 2>/dev/null
            return 124
        fi
        sleep 0.1
        bd_i=$((bd_i + 1))
    done
    wait "$bd_pid"
}

# wait_client <pid> <tenths of a second>: waits for a client that was started in the background. If it
# has not ended by then it is killed, and that is a failure of the test.
wait_client() {
    wc_i=0
    while running "$1"; do
        if [ "$wc_i" -ge "$2" ]; then
            kill -KILL "$1" 2>/dev/null
            bad "client $1 was still waiting for an answer after $(($2 / 10)) s and was killed"
            break
        fi
        sleep 0.1
        wc_i=$((wc_i + 1))
    done
    wait "$1" 2>/dev/null
}

kill_leftovers() {
    # The demos' restarter first (demo/restarter.c): while it runs, a service that is killed is started again.
    # And the lander's slm for the proxy (demo/lander/slm_proxy.sh), which runs as lander_slm.
    slay -f -Q -s SIGKILL restarter lander_slm >/dev/null 2>&1
    slay -f -Q -s SIGKILL tmr_proxy counter_client counter_svc prio_check edge_client ctl_client guidance_svc lander_sim dose_svc pump_sim pump_dash \
        dash >/dev/null 2>&1
}

# start_proxy <log file> [tmr_proxy options...] [-- counter_svc options...]
# Starts tmr_proxy with three counter_svc replicas and waits for the name.
start_proxy() {
    PLOG=$1
    shift
    sp_opts=
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        sp_opts="$sp_opts $1"
        shift
    done
    [ "$1" = "--" ] && shift
    ./tmr_proxy $sp_opts $SERVICE ./counter_svc "$@" >"$PLOG" 2>&1 &
    PROXY=$!
    if ! wait_until 100 test -e /dev/name/local/$SERVICE; then
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
        return 1
    fi
    return 0
}

# The lander demo (PLAN.md 2.10), for the parts of S6, S7 and S22 that fly lander_sim.
[ -f ./single_guidance.sh ] && . ./single_guidance.sh
[ -f ./slm_proxy.sh ] && . ./slm_proxy.sh
# start_guidance <log file> [tmr_proxy options...] [-- guidance_svc options...]
# Starts tmr_proxy as guidance.tmr with three guidance_svc replicas and waits for the name. SERVICE and
# STATUS are set to that group, so dstat and the rest read its status device.
start_guidance() {
    SERVICE=guidance.tmr
    STATUS=/dev/tmr/$SERVICE/status
    PLOG=$1
    shift
    sg_opts=
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        sg_opts="$sg_opts $1"
        shift
    done
    [ "$1" = "--" ] && shift
    ./tmr_proxy $sg_opts $SERVICE ./guidance_svc "$@" >"$PLOG" 2>&1 &
    PROXY=$!
    if ! wait_until 100 test -e /dev/name/local/$SERVICE; then
        bad "tmr_proxy did not attach the name $SERVICE"
        cat "$PLOG"
        return 1
    fi
    return 0
}

# lander_value <lander_sim log> <key>: a value from the line lander_sim prints when it has come down
lander_value() {
    grep '^lander_sim: service=.* outcome=' "$1" | tail -1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# fly <log file> <lander_sim options and service...>: flies one lander; it must come down within 60 s
fly() {
    fl_log=$1
    shift
    bounded 600 ./lander_sim "$@" >"$fl_log" 2>&1
    fl_rc=$?
    grep -v '^lander_sim: fault plan' "$fl_log"
    [ "$fl_rc" -eq 0 ] || bad "lander_sim $*: exit status $fl_rc"
}

# expect_lander_safe_stop <lander_sim log> <first tick without an answer>: after stop_proxy. The lander
# saw no wrong answer, flew by the backup law from that tick, landed, and counted exactly the requests
# the proxy refused: in SAFE_STOP (refused) and the one in flight when the group was lost (no_majority).
expect_lander_safe_stop() {
    el_refused=$(lander_value "$1" refused)
    check "lander: 0 wrong answers (wrong=$(lander_value "$1" wrong))" [ "$(lander_value "$1" wrong)" = 0 ]
    check "lander: landed (outcome=$(lander_value "$1" outcome) touchdown_mmps=$(lander_value "$1" touchdown_mmps))" \
        [ "$(lander_value "$1" outcome)" = LANDED ]
    if [ -n "$2" ]; then
        check "lander: flew by the backup law from tick $2 (backup_from=$(lander_value "$1" backup_from))" \
            [ "$(lander_value "$1" backup_from)" = "$2" ]
    else
        check "lander: flew by the backup law from some tick on (backup_from=$(lander_value "$1" backup_from))" \
            [ "$(lander_value "$1" backup_from)" -gt 0 ]
    fi
    check "lander: the requests it saw refused ($el_refused) are those the proxy refused ($(pstat refused)) and could not decide ($(pstat no_majority))" \
        [ "$el_refused" -eq $(($(pstat refused) + $(pstat no_majority))) ]
    check "lander: the first request without an answer was refused with EIO" \
        grep -q 'no answer from guidance (Input/output error); flying by the backup law' "$1"
    expect_stat mode SAFE_STOP
}

# policy_in_force: a QNX security policy is in force on this target (image/tmr.secpol; PLAN.md 6.14)
policy_in_force() {
    ./policy_probe id 2>/dev/null | grep -q '^policy_probe: policy=yes '
}

# type_of <pid>: the security type pidin gives for the process; "-" when it has none
type_of() {
    pidin -p "$1" -f _ 2>/dev/null | sed -n 2p | tr -d ' '
}

# stop_proxy: SIGTERM, which makes the proxy print its statistics; keeps them in STATS.
stop_proxy() {
    kill -TERM "$PROXY" 2>/dev/null
    wait "$PROXY"
    PROXY_RC=$?
    STATS=$(grep '^tmr_proxy: stats ' "$PLOG" | tail -1)
}

# pstat <key>: a value from the proxy's last statistics line
pstat() {
    echo "$STATS" | sed -n "s/.* $1=\([0-9A-Z_]*\).*/\1/p"
}

# expect_stat <key> <value>
expect_stat() {
    es_got=$(pstat "$1")
    if [ "$es_got" = "$2" ]; then
        ok "proxy: $1=$2"
    else
        bad "proxy: $1=$es_got, expected $2"
    fi
}

# replica_pid <slot>: the pid the proxy reported for that slot at start
replica_pid() {
    sed -n "s/^tmr_proxy: replica slot=$1 .*pid=\([0-9]*\) .*state=HEALTHY\$/\1/p" "$PLOG" | head -1
}

# The status device of the running proxy (PLAN.md 2.8): key=value lines.
STATUS=/dev/tmr/$SERVICE/status

# dstat <key>: a value read from the status device now
dstat() {
    sed -n "s/^$1=//p" "$STATUS" 2>/dev/null
}

# dstat_is <key> <value>: for wait_until
dstat_is() {
    [ "$(dstat "$1")" = "$2" ]
}

# expect_dstat <key> <value>
expect_dstat() {
    ed_got=$(dstat "$1")
    if [ "$ed_got" = "$2" ]; then
        ok "status device: $1=$2"
    else
        bad "status device: $1=$ed_got, expected $2"
    fi
}

# expect_replica <slot> <state> <generation>: what the status device says about one slot
expect_replica() {
    er_got="$(dstat "replica.$1.state") gen=$(dstat "replica.$1.gen") name=$(dstat "replica.$1.name")"
    if [ "$er_got" = "$2 gen=$3 name=$SERVICE.r$1.g$3" ]; then
        ok "status device: slot $1 is $er_got"
    else
        bad "status device: slot $1 is $er_got, expected $2 gen=$3 name=$SERVICE.r$1.g$3"
    fi
}

# The counters that are both in the status device and in the statistics the proxy prints when it stops.
COUNTERS="received voted no_majority refused rejected faults_detected faults_masked pulses_dropped
unblock_ignored detect_crash detect_timeout detect_mismatch suspects starts restarts starts_failed replicas_failed
resyncs_started resyncs_completed resyncs_aborted snapshot_mismatch detect_scrub scrubs_started scrubs_completed
scrubs_aborted scrub_mismatch ctl_accepted ctl_refused operator_restarts group_resets"

# expect_snapshot_is_stats <file>: a copy of the status device, taken just before the proxy was stopped,
# says the same as the statistics the proxy printed on its way out. Call after stop_proxy.
expect_snapshot_is_stats() {
    ess_diff=
    for ess_k in mode $COUNTERS; do
        ess_a=$(sed -n "s/^$ess_k=//p" "$1")
        ess_b=$(pstat "$ess_k")
        [ -n "$ess_a" ] && [ "$ess_a" = "$ess_b" ] || ess_diff="$ess_diff $ess_k(device='$ess_a' exit='$ess_b')"
    done
    if [ -z "$ess_diff" ]; then
        ok "status device: mode and all $(echo $COUNTERS | wc -w | tr -d ' ') counters equal the statistics the proxy printed when it stopped"
    else
        bad "status device and exit statistics differ:$ess_diff"
    fi
}

# expect_client_clean <log file>: a client that ran until it was stopped. Every request it sent was
# answered correctly, however many those were.
expect_client_clean() {
    ecc_line=$(grep '^counter_client: requests=' "$1" | tail -1)
    ecc_n=$(echo "$ecc_line" | sed -n 's/^counter_client: requests=\([0-9]*\) .*/\1/p')
    if [ -n "$ecc_n" ] && [ "$ecc_n" -gt 0 ] \
        && [ "$ecc_line" = "counter_client: requests=$ecc_n correct=$ecc_n wrong=0 errors=0" ] && grep -q '^PASS$' "$1"; then
        ok "client: requests=$ecc_n correct=$ecc_n wrong=0 errors=0"
    else
        bad "client: '$ecc_line', expected every request correct, 0 wrong and 0 errors"
    fi
}

# client_acked <log file>: the sum of the deltas of every request the client had answered
client_acked() {
    sed -n 's/^counter_client: acked_sum=\([0-9]*\) .*/\1/p' "$1" | tail -1
}

# replica_total <slot>: the total that slot's replica holds, said by the replica itself, past the proxy.
# A replica answers nobody but its proxy (test S19), so the test cannot send it a GET. counter_svc prints
# the total it holds when it gets SIGUSR1, on its standard output, which is the proxy's log.
replica_total() {
    rt_pic=$(cat "$STATUS" 2>/dev/null)
    rt_name=$(echo "$rt_pic" | sed -n "s/^replica\.$1\.name=//p")
    rt_pid=$(echo "$rt_pic" | sed -n "s/^replica\.$1\.pid=//p")
    # A slot without a process reads as pid 0, and "kill 0" would signal this script and all it started.
    [ "${rt_pid:-0}" -gt 0 ] || return 1
    rt_before=$(grep -c "^counter_svc: $rt_name holds total=" "$PLOG")
    kill -USR1 "$rt_pid" 2>/dev/null || return 1
    rt_i=0
    while [ "$rt_i" -lt 50 ]; do
        if [ "$(grep -c "^counter_svc: $rt_name holds total=" "$PLOG")" -gt "$rt_before" ]; then
            sed -n "s/^counter_svc: $rt_name holds total=//p" "$PLOG" | tail -1
            return 0
        fi
        sleep 0.1
        rt_i=$((rt_i + 1))
    done
    return 1
}

# expect_totals <expected> [slots]: the group's total, read through the proxy, and the total each of the
# given replicas holds (default: all three) are all the expected one
expect_totals() {
    et_group=$(./counter_client -g $SERVICE 2>/dev/null | sed -n 's/^total=//p')
    et_all="group=$et_group"
    et_ok=1
    [ "$et_group" = "$1" ] || et_ok=0
    for et_s in ${2:-0 1 2}; do
        et_t=$(replica_total "$et_s")
        et_all="$et_all slot$et_s=$et_t"
        [ "$et_t" = "$1" ] || et_ok=0
    done
    if [ $et_ok -eq 1 ]; then
        ok "totals equal what the clients had acknowledged, $1 ($et_all)"
    else
        bad "totals differ from what the clients had acknowledged, $1 ($et_all)"
    fi
}

# inject <kind> <slot>: one fault in the replica that is in that slot now.
#   kill  SIGKILL: a crash                       counted by the proxy as detect_crash
#   stop  SIGSTOP: a replica that stops answering  found by the request deadline
#   flip  SIGUSR2: one bit of its state flips    found by the vote, at its next answer
inject() {
    in_pid=$(dstat "replica.$2.pid")
    # A slot without a process reads as pid 0, and "kill 0" would signal this script and all it started.
    [ "${in_pid:-0}" -gt 0 ] || return 1
    case $1 in
    kill) kill -KILL "$in_pid" ;;
    stop) kill -STOP "$in_pid" ;;
    flip) kill -USR2 "$in_pid" ;;
    esac
}

# resync_at <step> <slot> <generation>: true if one picture of the status device shows a resync of that
# generation of that slot at that step. Sets RA_PID to the pid of that replica, from the same picture.
resync_at() {
    ra_pic=$(cat "$STATUS" 2>/dev/null)
    RA_PID=$(echo "$ra_pic" | sed -n "s/^replica\.$2\.pid=//p")
    echo "$ra_pic" | grep -q "^resync_step=$1\$" && echo "$ra_pic" | grep -q "^resync_slot=$2\$" \
        && echo "$ra_pic" | grep -q "^replica\.$2\.gen=$3\$" && [ "${RA_PID:-0}" -gt 0 ]
}

# send_blocked <pid>: true if pidin shows that client SEND-blocked on the proxy; the tests take that to mean
# the proxy has not received its request yet.
send_blocked() {
    pidin -p "$1" -F '%J %B' 2>/dev/null | grep -q "^SEND  *$PROXY "
}

# reply_blocked <pid>: true if pidin shows that client REPLY-blocked on the proxy; the tests take that to mean
# the proxy has received its request and not answered it.
reply_blocked() {
    pidin -p "$1" -F '%J %B' 2>/dev/null | grep -q "^REPLY  *$PROXY "
}

# le64 <decimal>: the 8 bytes of a 64-bit number as the counter service holds them, in hex
le64() {
    l_h=$(printf '%016x' "$1")
    l_o=
    while [ -n "$l_h" ]; do
        l_o="${l_h%"${l_h#??}"}$l_o"
        l_h=${l_h#??}
    done
    echo "$l_o"
}

# expect_ctl <expected line without the "ctl_client: " prefix> <ctl_client arguments...>
# One control message, sent by a process that is not the proxy.
expect_ctl() {
    x_want=$1
    shift
    x_got=$(bounded 100 ./ctl_client "$@" 2>&1)
    if [ "$x_got" = "ctl_client: $x_want" ]; then
        ok "ctl_client $*: $x_want"
    else
        bad "ctl_client $*: '$x_got', expected 'ctl_client: $x_want'"
    fi
}

# progress_of <client log>: the last "progress <n>" the client printed, 0 if none
progress_of() {
    po_n=$(sed -n 's/^progress //p' "$1" | tail -1)
    echo "${po_n:-0}"
}

# progress_past <client log> <n>: for wait_until
progress_past() {
    [ "$(progress_of "$1")" -gt "$2" ]
}

# expect_log <description> <extended regular expression>: a line of the proxy's log matches
expect_log() {
    if grep -E -q "$2" "$PLOG"; then
        ok "$1: $(grep -E "$2" "$PLOG" | head -1)"
    else
        bad "$1: no line of the proxy's log matches '$2'"
    fi
}

# expect_log_count <description> <extended regular expression> <count>
expect_log_count() {
    elc_n=$(grep -E -c "$2" "$PLOG")
    if [ "$elc_n" -eq "$3" ]; then
        ok "$1: $3"
    else
        bad "$1: $elc_n, expected $3"
    fi
}

# client_counts <client log>: sets C_SENT, C_CORRECT, C_WRONG and C_ERRORS from the client's last line
client_counts() {
    cc_line=$(grep '^counter_client: requests=' "$1" | tail -1)
    C_SENT=$(echo "$cc_line" | sed -n 's/.*requests=\([0-9]*\).*/\1/p')
    C_CORRECT=$(echo "$cc_line" | sed -n 's/.* correct=\([0-9]*\).*/\1/p')
    C_WRONG=$(echo "$cc_line" | sed -n 's/.* wrong=\([0-9]*\).*/\1/p')
    C_ERRORS=$(echo "$cc_line" | sed -n 's/.* errors=\([0-9]*\).*/\1/p')
}

# proxy_idle: true if one picture of the status device shows no request open: every message the proxy
# has received has been answered, with a voted answer or a refusal.
proxy_idle() {
    pi_pic=$(cat "$STATUS" 2>/dev/null)
    pi_sum=0
    for pi_k in voted no_majority refused rejected; do
        pi_sum=$((pi_sum + $(echo "$pi_pic" | sed -n "s/^$pi_k=//p")))
    done
    [ "$(echo "$pi_pic" | sed -n 's/^received=//p')" -eq "$pi_sum" ]
}

# hold_client <pid>: stops a client (SIGSTOP) and waits until the request it may have been in is answered.
# A fault injected now is certain not to land inside a request. release_client <pid> lets it go on.
hold_client() {
    kill -STOP "$1"
    sleep 0.2
    wait_until 20 proxy_idle || bad "the proxy still had a request open after the client was stopped"
}
release_client() {
    kill -CONT "$1"
}

# svc_count_is <n>: for wait_until
svc_count_is() {
    svc_look
    [ "$SVC_N" -eq "$1" ]
}

# expect_svc_count <n> <description>: that many counter_svc processes are running, counted from /proc
# (svc_look). A count that differs is printed with what was seen, so that a failure says what was there:
# each process that was counted, with its parent and state, a second look, and what pidin -P lists.
expect_svc_count() {
    svc_look
    esc_n=$SVC_N
    esc_pids=$SVC_PIDS
    if [ "$esc_n" -eq "$1" ]; then
        ok "$2"
    else
        bad "$2: $esc_n were seen in /proc, not $1 (pids:$esc_pids)"
        for esc_p in $esc_pids; do
            pidin -p "$esc_p" -F "%a %e %N %J %A" 2>&1 | sed 's/^/  | /'
        done
        svc_look
        echo "  | a second look at /proc: $SVC_N (pids:$SVC_PIDS)"
        echo "  | pidin -P counter_svc, for comparison:"
        pidin -P counter_svc -F "%a %e %N %J" 2>&1 | sed 's/^/  | /'
    fi
}

# expect_slot_gone <slot>: no process that the proxy started for that slot exists any more. The pids are
# those the proxy's own log names for the slot, and each is looked for in /proc: it asks directly whether
# a replica was left running after its slot was given up.
expect_slot_gone() {
    esg_left=
    esg_n=0
    for esg_p in $(sed -n "s/^tmr_proxy: .*slot=$1 \(gen=[0-9]* \)\{0,1\}pid=\([0-9]*\).*/\2/p" "$PLOG" | sort -u); do
        [ "$esg_p" -gt 0 ] || continue
        esg_n=$((esg_n + 1))
        [ -e "/proc/$esg_p" ] && esg_left="$esg_left $esg_p"
    done
    if [ "$esg_n" -gt 0 ] && [ -z "$esg_left" ]; then
        ok "slot $1: none of the $esg_n processes the proxy started for it exists any more (/proc/<pid>)"
    elif [ "$esg_n" -eq 0 ]; then
        bad "slot $1: the proxy's log names no process for it"
    else
        bad "slot $1: of the $esg_n processes the proxy started for it, these still exist:$esg_left"
        for esg_p in $esg_left; do
            pidin -p "$esg_p" -F "%a %e %N %J %A" 2>&1 | sed 's/^/  | /'
        done
    fi
}

# svc_look: counts the counter_svc processes that are running, from /proc. Sets SVC_N to the number and
# SVC_PIDS to their pids. It reads /proc/<pid>/exefile of every process and counts those that name
# counter_svc; one whose file cannot be read is not counted. It starts no process and no pipeline (see running() above).
svc_look() {
    SVC_N=0
    SVC_PIDS=
    for sl_d in /proc/[0-9]*; do
        sl_exe=
        read -r sl_exe 2>/dev/null <"$sl_d/exefile"
        case $sl_exe in
        */counter_svc)
            SVC_N=$((SVC_N + 1))
            SVC_PIDS="$SVC_PIDS ${sl_d#/proc/}"
            ;;
        esac
    done
}

# program_count <program>: how many processes run that program (its file name), counted as svc_look counts
program_count() {
    pc_n=0
    for pc_d in /proc/[0-9]*; do
        pc_exe=
        read -r pc_exe 2>/dev/null <"$pc_d/exefile"
        case $pc_exe in
        */"$1") pc_n=$((pc_n + 1)) ;;
        esac
    done
    echo "$pc_n"
}

# svc_processes: how many counter_svc processes are running (svc_look)
svc_processes() {
    svc_look
    echo "$SVC_N"
}

# replica_state <slot>: its state in the proxy's last report
replica_state() {
    grep "^tmr_proxy: replica slot=$1 " "$PLOG" | tail -1 | sed 's/.*state=//'
}

# expect_states <state of slot 0> <slot 1> <slot 2>
expect_states() {
    es_all="$(replica_state 0) $(replica_state 1) $(replica_state 2)"
    if [ "$es_all" = "$1 $2 $3" ]; then
        ok "proxy: replicas are $es_all"
    else
        bad "proxy: replicas are $es_all, expected $1 $2 $3"
    fi
}

# expect_client <log file> <n>: the client finished with n correct, 0 wrong, 0 errors
expect_client() {
    ec_line=$(grep '^counter_client: requests=' "$1" | tail -1)
    if [ "$ec_line" = "counter_client: requests=$2 correct=$2 wrong=0 errors=0" ] && grep -q '^PASS$' "$1"; then
        ok "client: requests=$2 correct=$2 wrong=0 errors=0"
    else
        bad "client: '$ec_line', expected correct=$2 wrong=0 errors=0"
    fi
}

# proxy_events: the lines of the proxy log that record what happened to the group once it was serving
# (all of them if it never served), and the statistics
proxy_events() {
    if grep -q '^tmr_proxy: serving ' "$PLOG"; then
        sed -n '/^tmr_proxy: serving /,$p' "$PLOG"
    else
        cat "$PLOG"
    fi | grep -E '^tmr_proxy: (fault|suspect|cleared|no majority|starting|start failed|failed|fatal|replica slot=|resync|scrub|operator|state contract)|^counter_svc: '
    echo "$STATS"
}

show_processes() {
    echo "pid tid ppid name thread prio state blocked-on:"
    pidin -P tmr_proxy -F "%a %b %e %N %h %p %J %B" | sed 1d
    pidin -P counter_svc -F "%a %b %e %N %h %p %J %B" | sed 1d
}

last_progress() {
    grep '^progress' "$1" | tail -1
}

# others <slot>: the two other slots
others() {
    case $1 in
    0) echo "1 2" ;;
    1) echo "0 2" ;;
    *) echo "0 1" ;;
    esac
}

# states_with_down <slot>: the three expected states when only that slot is DOWN
states_with_down() {
    case $1 in
    0) echo "DOWN HEALTHY HEALTHY" ;;
    1) echo "HEALTHY DOWN HEALTHY" ;;
    *) echo "HEALTHY HEALTHY DOWN" ;;
    esac
}

# ---- A proxy that is restarted and takes the state over (tmr_proxy -k; PLAN.md 13.13; tests S30 to S32) ----
# The test script is the launcher: it starts the proxy, kills it and starts it again.
#
# KEEP is the record file. It is root's, in the directory of the programs, which is root's too.
KEEP=${KEEP:-$PWD/keep.record}
LOCKNAME=/dev/name/local/tmr-proxy

# forget_group: no proxy, no replica and no record are left of whatever ran before
forget_group() {
    kill_leftovers
    rm -f "$KEEP"
}

# start_keep <log file> [tmr_proxy options...] [-- counter_svc options...]: start_proxy with -k
start_keep() {
    sk_log=$1
    shift
    start_proxy "$sk_log" -k "$KEEP" "$@"
}

# kill_proxy: SIGKILL to the proxy, as a crash is; returns when proxy_gone holds (its /proc entry and its names)
kill_proxy() {
    kill -KILL "$PROXY" 2>/dev/null
    wait "$PROXY" 2>/dev/null
    wait_until 100 proxy_gone || bad "10 s after the kill of the proxy (pid $PROXY), proxy_gone does not hold"
}
proxy_gone() {
    ! [ -e "/proc/$PROXY" ] && ! [ -e "/dev/name/local/$SERVICE" ] && ! [ -e "$LOCKNAME.$SERVICE" ]
}

# record_value <key>: a value from the record file, from the copy with the higher number of those that
# are whole (a line "sum=" ends a copy). Read by the test itself, as root, past the proxy.
record_value() {
    tr '\000' '\n' <"$KEEP" 2>/dev/null | awk -F= -v key="$1" '
        $1 == "tmr-record 2" { delete cur; next }
        $1 == "sum" { if (cur["seq"] + 0 >= best) { best = cur["seq"] + 0; val = cur[key] } next }
        NF >= 2 { cur[$1] = $2 }
        END { print val }'
}

# expect_record <key> <value>
expect_record() {
    er_v=$(record_value "$1")
    if [ "$er_v" = "$2" ]; then
        ok "record: $1=$2"
    else
        bad "record: $1=$er_v, expected $2"
    fi
}

# note_replicas: remembers the three replicas of the running group in OLD0, OLD1, OLD2 (pids) and OLDGEN
note_replicas() {
    OLD0=$(dstat replica.0.pid)
    OLD1=$(dstat replica.1.pid)
    OLD2=$(dstat replica.2.pid)
    OLDGEN="$(dstat replica.0.gen) $(dstat replica.1.gen) $(dstat replica.2.gen)"
}

# total_of_pid <pid> <name>: the total that process holds, said by itself on SIGUSR1 into the log <log>
total_of_pid() {
    tp_before=$(grep -c "^counter_svc: $2 holds total=" "$3")
    kill -USR1 "$1" 2>/dev/null || return 1
    tp_i=0
    while [ "$tp_i" -lt 50 ]; do
        if [ "$(grep -c "^counter_svc: $2 holds total=" "$3")" -gt "$tp_before" ]; then
            sed -n "s/^counter_svc: $2 holds total=//p" "$3" | tail -1
            return 0
        fi
        sleep 0.1
        tp_i=$((tp_i + 1))
    done
    return 1
}

# expect_taken_over <agree list, e.g. 0,1,2> <survivors found> <total>: the running proxy has taken the
# state over from the old replicas (OLD0..2 of note_replicas): its verdict, three new processes, the old
# ones gone, TRIPLEX, nothing resynced, and the total in the group and in each new replica.
expect_taken_over() {
    expect_log "the proxy's verdict" "^tmr_proxy: takeover: verdict=take_over digest=[0-9a-f]{16} agree=$1 of survivors=$2\$"
    expect_log "the take-over was completed" '^tmr_proxy: takeover completed: mode=TRIPLEX '
    expect_dstat mode TRIPLEX
    expect_dstat keep_phase SERVING
    expect_dstat takeovers 1
    for eto_s in 0 1 2; do
        eto_p=$(dstat "replica.$eto_s.pid")
        case " $OLD0 $OLD1 $OLD2 " in
        *" $eto_p "*) bad "slot $eto_s: the replica (pid $eto_p) is one of the old ones" ;;
        *) [ "${eto_p:-0}" -gt 0 ] && ok "slot $eto_s: a new process (pid $eto_p)" || bad "slot $eto_s has no process" ;;
        esac
    done
    eto_left=
    for eto_p in $OLD0 $OLD1 $OLD2; do
        [ "${eto_p:-0}" -gt 0 ] && [ -e "/proc/$eto_p" ] && eto_left="$eto_left $eto_p"
    done
    check "the old replicas are gone (still there:${eto_left:- none})" [ -z "$eto_left" ]
    expect_svc_count 3 "three counter_svc processes are running"
    expect_dstat resyncs_started 0
    expect_totals "$3"
}

# expect_latched <reason>: the running proxy is in SAFE_STOP by the record's latch, has started nothing and
# refuses a request with EIO
expect_latched() {
    expect_dstat mode SAFE_STOP
    expect_dstat keep_phase SAFE_STOP
    expect_dstat keep_reason "$1"
    expect_record phase SAFE_STOP
    expect_record reason "$1"
    expect_dstat starts 0
    el_out=$(bounded 50 ./counter_client -a 1 $SERVICE 2>&1)
    case $el_out in
    *"failed: Input/output error"*) ok "a request is refused with EIO" ;;
    *) bad "a request was not refused with EIO: $el_out" ;;
    esac
}

# finish <test id>: print the verdict and exit
finish() {
    kill_leftovers
    if [ "$fail" -eq 0 ]; then
        echo "$1 PASS"
    else
        echo "$1 FAIL"
    fi
    exit "$fail"
}
