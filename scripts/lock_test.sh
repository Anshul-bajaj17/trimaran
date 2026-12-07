#!/bin/bash
# make lock-test: one run at a time on the VM. Added on 25 November 2026 (PLAN.md 6.10.2).
#
# Every demo, sweep, campaign and test run begins and ends each scene by stopping every program of the
# demo's names on the target, and they share one dash name and one record file there. Two of them on the
# one VM at once therefore stop each other's scenes: a make demo-pump that was being watched lost its
# scene 2 to an S26 run started beside it. This test runs on the build host, against the VM:
#
#   part 1  make demo-pump (scenes 1 and 2) under a pseudo-terminal of 110x40; while it is in scene 1,
#           make demo is started beside it
#   part 2  the same the other way round: make demo under the pseudo-terminal, make demo-pump beside it
#   part 3  while make demo-pump runs, scripts/run_target_tests.sh and scripts/deploy.sh are started
#   part 4  a lock left by a run that is gone (its process does not exist) is taken over
#   part 5  what a left-over lock looks like to the next run, with scripts/deploy.sh as that run:
#           its process does not exist; its process number has since been given to another process (one
#           that started after the lock was taken); and, against both, a lock whose holder is alive
#
# scripts/lock_test.sh stale runs part 5 alone: it needs no demo and ends within a minute.
#
# Passes when
#   - the run started second refuses at once, with an exit status that is not 0, and says that the VM is
#     in use and by what; nothing of the first is stopped or replaced
#   - the first run draws every one of its scenes in full: each scene's caption is on many pictures, the
#     last picture of each scene shows its outcome, and its record has the outcome of both sides of each
#     scene with the scene's seed
#   - after a run has ended, the next one starts; a stale lock does not block it, and the run that
#     takes it over says so, with the owner line of the lock it found
#   - a lock whose holder is alive is refused, also when the holder is not a run of this repository's
#     scripts: only a process that started after the lock was taken is known not to hold it
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh"
cd "$ROOT" || exit 2

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
PASS=0
FAIL=0
ok() { echo "  ok:   $*"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }
check() {
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

ip=$(tmr_vm_ip) || { echo "lock-test: VM not reachable" >&2; exit 1; }
# 20 ms a tick, so that a scene lasts long enough for a second run to start inside it
export DEMO_PACE=20 DEMO_HOLD=300 DEMO_LATE=300

# under_pty <typescript> <command>: runs the command in a pseudo-terminal of 110 columns by 40 rows
under_pty() {
    script -q -e -c "stty rows 40 cols 110; $2" "$1" >/dev/null 2>&1
}

# wait_for <file> <text> <seconds>
wait_for() {
    local i=0
    while [ "$i" -lt "$3" ]; do
        grep -a -q "$2" "$1" 2>/dev/null && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# pictures <typescript> <caption start>: how many pictures carry that caption
pictures() {
    grep -a -o "$2" "$1" | wc -l
}

# refused <output> <status>: the run that came second refused, and said why
refused() {
    [ "$2" -ne 0 ] && grep -q 'the VM is in use' "$1"
}

# record_is <record> <program> <service> <seed> <pattern>: the record's line for that service and seed
# matches the pattern, which is what an undisturbed run of that scene gives
record_is() {
    grep "^$2: service=$3 seed=$4 outcome=" "$1" | grep -q "$5"
}

# pair <name> <first command> <first record> <scene-1 caption> <scene-2 caption> <second command>
#      <expectations...>: each expectation is "<program> <service> <seed> <pattern>" for the first run's record
pair() {
    local ts="$SCRATCH/$1.typescript" out="$SCRATCH/$1.second" rec="$3" rc e
    echo "== lock-test $1: $2, and beside it: $6 =="
    under_pty "$ts" "$2" &
    local first=$!
    if ! wait_for "$ts" "$4" 120; then
        bad "the first run drew its scene 1"
        wait "$first"
        return
    fi
    ok "the first run is drawing its scene 1"
    bash -c "$6" >"$out" 2>&1 </dev/null
    rc=$?
    echo "-- the second run ended with status $rc and said:"
    sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$out" | grep -v '^ *$' | tail -4 | sed 's/^/  | /'
    check "the second run refused, and said the VM is in use" refused "$out" "$rc"
    wait "$first"
    check "the first run drew scene 1 ($(pictures "$ts" "$4") pictures)" [ "$(pictures "$ts" "$4")" -ge 10 ]
    check "the first run drew scene 2 ($(pictures "$ts" "$5") pictures)" [ "$(pictures "$ts" "$5")" -ge 10 ]
    echo "-- the first run's record:"
    grep -E '^(lander_sim|pump_sim): service=.* outcome=' "$3" | cut -c1-110 | sed 's/^/  | /'
    shift 6
    for e in "$@"; do
        # shellcheck disable=SC2086
        check "the first run's record: $e" record_is "$rec" $e
    done
}

# stale_case <name> <owner line> <expect: taken|refused> <description>: puts the lock on the target with
# that owner line and starts scripts/deploy.sh against it
stale_case() {
    local out="$SCRATCH/stale.$1" rc
    tmr_ssh "$ip" "rm -rf /tmp/tmr-lock; mkdir /tmp/tmr-lock && echo '$2' >/tmp/tmr-lock/owner"
    scripts/deploy.sh >"$out" 2>&1 </dev/null
    rc=$?
    echo "-- $4: the lock said '$2'; scripts/deploy.sh ended with status $rc and said:"
    grep -E 'note:|in use|Nothing was started|could not' "$out" | sed 's/^/  | /'
    if [ "$3" = taken ]; then
        check "$4: the run started (status $rc)" [ "$rc" -eq 0 ]
        check "$4: it says that the lock was left by a run that is gone, and by which" \
            grep -q "note: the VM's lock was left by a run that is gone ($2); taking it over" "$out"
        check "$4: no lock is left behind" tmr_ssh "$ip" "[ ! -e /tmp/tmr-lock ]"
    else
        check "$4: the run refused, and said the VM is in use" refused "$out" "$rc"
        check "$4: the lock is still there, with its owner line" tmr_ssh "$ip" "grep -q -F '$2' /tmp/tmr-lock/owner"
    fi
    tmr_ssh "$ip" "rm -rf /tmp/tmr-lock"
}

stale_part() {
    local bystander now
    echo "== lock-test part 5: left-over locks, and one that is held =="
    stale_case gone "$(hostname):999999:$(date +%s) a run whose process is gone" taken "the holder's process does not exist"
    # A process that is alive, and has nothing to do with the lock.
    sleep 600 &
    bystander=$!
    sleep 3
    now=$(date +%s)
    stale_case reused "$(hostname):$bystander:$((now - 3600)) a run whose process number another process has now" taken \
        "the holder's process number belongs to a process that started after the lock was taken"
    stale_case alive "$(hostname):$bystander:$now a run that is alive" refused "the holder is alive"
    stale_case elsewhere "some-other-host:999999:$now a run on another host" refused "the holder is on another host"
    kill "$bystander" 2>/dev/null
}

if [ "${1:-}" = stale ]; then
    stale_part
    echo "lock-test: $PASS passed, $FAIL failed"
    [ "$FAIL" -eq 0 ] && { echo "lock-test stale PASS"; exit 0; }
    echo "lock-test stale FAIL"
    exit 1
fi

DAY=$(date -u +%Y%m%d)
PUMP_OK=("pump_sim dose.single 1 DELIVERED_AS_PRESCRIBED" "pump_sim dose.tmr 1 DELIVERED_AS_PRESCRIBED"
         "pump_sim dose.single 4 OVER_INFUSION" "pump_sim dose.tmr 4 DELIVERED_AS_PRESCRIBED.*wrong=0")
LANDER_OK=("lander_sim guidance.single 1 SOFT_LANDING" "lander_sim guidance.tmr 1 SOFT_LANDING"
           "lander_sim guidance.single 8 CRASHED" "lander_sim guidance.tmr 8 wrong=0.*SOFT_LANDING")
pair pump-then-lander "DEMO_SCENES='1 2' TMR_REPORT_TAG=lock-a-wip scripts/demo_pump.sh" \
    "reports/demo-pump-$DAY-lock-a-wip.txt" "Scene 1 of 5  seed" "Scene 2 of 5  seed 4" \
    "DEMO_SCENES=1 TMR_REPORT_TAG=lock-b-wip scripts/demo.sh" "${PUMP_OK[@]}"
pair lander-then-pump "DEMO_SCENES='1 2' TMR_REPORT_TAG=lock-c-wip scripts/demo.sh" \
    "reports/demo-$DAY-lock-c-wip.txt" "Scene 1 of 4  seed" "Scene 2 of 4  seed 8" \
    "DEMO_SCENES=1 TMR_REPORT_TAG=lock-d-wip scripts/demo_pump.sh" "${LANDER_OK[@]}"
pair pump-then-tests "DEMO_SCENES='1 2' TMR_REPORT_TAG=lock-e-wip scripts/demo_pump.sh" \
    "reports/demo-pump-$DAY-lock-e-wip.txt" "Scene 1 of 5  seed" "Scene 2 of 5  seed 4" \
    "TMR_REPORT_TAG=lock-f-wip scripts/run_target_tests.sh s01_no_faults; s=\$?; scripts/deploy.sh; d=\$?; [ \$s -ne 0 ] && [ \$d -ne 0 ] && exit 3; exit 0" \
    "${PUMP_OK[@]}"

echo "== lock-test stale: a lock whose run is gone =="
tmr_ssh "$ip" "mkdir -p /tmp/tmr-lock && echo '$(hostname):999999:0 a run that is gone' >/tmp/tmr-lock/owner"
DEMO_SCENES=1 TMR_REPORT_TAG=lock-g-wip scripts/demo_pump.sh >"$SCRATCH/stale.out" 2>&1 </dev/null
rc=$?
check "a run starts over a lock left by a run that is gone (status $rc)" [ "$rc" -eq 0 ]
check "and its record has scene 1 as it should be" record_is "reports/demo-pump-$DAY-lock-g-wip.txt" pump_sim dose.tmr 1 DELIVERED_AS_PRESCRIBED
check "no lock is left behind" tmr_ssh "$ip" "[ ! -e /tmp/tmr-lock ]"

stale_part

echo "lock-test: $PASS passed, $FAIL failed"
if [ "$FAIL" -eq 0 ]; then
    echo "lock-test PASS"
    exit 0
fi
echo "lock-test FAIL"
exit 1
