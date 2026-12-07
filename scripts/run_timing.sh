#!/bin/bash
# Timings of this project's own software on the running VM (TIMING.md):
#   1. the time tmr_proxy adds to one request
#   2. the time from a replica fault (SIGKILL) to its rejoin, for each state size
#   3. how long the client is held meanwhile
# measured from outside by tests/timing/tmr_timing.c, one run at a time by tests/timing/timing_target.sh.
#
# The transcript, reports/timing-<date>[-<TMR_REPORT_TAG>].txt, holds only those figures, with their counts,
# settings and the polling resolution. The raw samples (paired differences and one line per fault) are kept
# under build/timing/ on the build host, which git ignores; nothing is left on the target.
#
# Build first with "make", or use "make timing", which builds tmr_timing as well and runs this.
# Settings, from the environment:
#   TIMING_RUNS=10         runs of measurement 1, each with a new proxy and a new counter_svc -B
#   TIMING_PAIRS=10000     pairs counted in each run, after TIMING_WARMUP=1000 that are not
#   TIMING_FAULT_RUNS=3    runs of measurements 2 and 3 for each state size, each with a new proxy
#   TIMING_FAULTS=200      faults in each of those runs
#   TIMING_PADS="0 16384 65528"
#                          counter_svc -p for each state size; 0 runs it without -p (the state is the 8-byte
#                          total); 65528 makes the state 65,536 bytes, the most the proxy takes
#   TIMING_POLL_US=250     the least time between the start of one read of the status device and the next
#   TIMING_SETTLE=400      load requests answered after a rejoin before the next kill
#   TIMING_POLL_CHECK_US=1000
#                          one more run of TIMING_FAULTS faults, state 8 bytes, with the status device read at
#                          least this far apart: whether the polling changes what it measures. Empty: no check
# TMR_REPORT_TAG=<tag> adds -<tag> to the transcript's name; one that ends in -wip is not kept by git.
# Exit status: 0 if every run was valid (every check of tmr_timing passed), 1 otherwise.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "make timing${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)}" || exit 1

RUNS=${TIMING_RUNS:-10}
PAIRS=${TIMING_PAIRS:-10000}
WARMUP=${TIMING_WARMUP:-1000}
FAULT_RUNS=${TIMING_FAULT_RUNS:-3}
FAULTS=${TIMING_FAULTS:-200}
PADS=${TIMING_PADS:-0 16384 65528}
POLL_US=${TIMING_POLL_US:-250}
SETTLE=${TIMING_SETTLE:-400}
POLL_CHECK_US=${TIMING_POLL_CHECK_US-1000}

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
STAMP="$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}"
RAW="$ROOT/build/timing/$STAMP-$(date -u +%H%M%S)"
REPORT="$ROOT/reports/timing-$STAMP.txt"
mkdir -p "$ROOT/reports" "$RAW"

LABEL="Measured on QNX 8.0 under QEMU, on a Windows laptop under WSL 2. Not representative of hardware."

# pct <file of integers> <p>: the p-th percentile, nearest rank; "max" for the largest
pct() {
    sort -n "$1" | awk -v p="$2" '{ v[NR] = $1 } END {
        if (NR == 0) { print "-"; exit }
        if (p == "max") { print v[NR]; exit }
        r = int((NR * p + 99) / 100); if (r < 1) r = 1; print v[r] }'
}

# row <label> <file of nanoseconds> <unit: us or ms>: count, median, p99, max
row() {
    local n m p x div
    n=$(wc -l <"$2" | tr -d ' ')
    m=$(pct "$2" 50)
    p=$(pct "$2" 99)
    x=$(pct "$2" max)
    if [ "$3" = us ]; then div=1000; else div=1000000; fi
    awk -v l="$1" -v n="$n" -v m="$m" -v p="$p" -v x="$x" -v d="$div" -v u="$3" \
        'BEGIN { printf "  %-54s %6d %9.3f %9.3f %9.3f  %s\n", l, n, m / d, p / d, x / d, u }'
}

# field <key> <file>: the values of " key=", one a line
field() {
    sed -n "s/.* $1=\([-0-9]*\).*/\1/p" "$2"
}

# sum <file>: the sum of its numbers
sum() {
    awk '{ s += $1 } END { print s + 0 }' "$1"
}

# fault_runs <tag> <pad> <poll us> <runs> <state label>: that many runs of the fault measurement; the samples
# go to $RAW/fault-<tag>.all and the summary lines to $RAW/fault-<tag>.sum
fault_runs() {
    local tag=$1 pad=$2 poll=$3 runs=$4 what=$5 r rc out
    : >"$RAW/fault-$tag.all"
    : >"$RAW/fault-$tag.sum"
    for r in $(seq 1 "$runs"); do
        tmr_ssh "$ip" "sh $DEST/timing_target.sh fault $FAULTS $pad $poll $SETTLE $((pad + poll + r))" \
            >"$RAW/fault-$tag-$r.out" 2>&1
        rc=$?
        grep '^f ' "$RAW/fault-$tag-$r.out" >>"$RAW/fault-$tag.all"
        grep '^fault ' "$RAW/fault-$tag-$r.out" >>"$RAW/fault-$tag.sum"
        out=$(grep -v '^f ' "$RAW/fault-$tag-$r.out")
        echo "$out" | sed "s/^/  $what, run $r: /"
        if [ $rc -ne 0 ] || ! echo "$out" | grep -q 'valid=yes'; then
            echo "  $what, run $r: NOT VALID (exit status $rc)"
            all=1
        fi
    done
}

# fault_rows <tag> <state label>: the rows of the results table for one set of fault runs
fault_rows() {
    local k n
    field rejoin_ns "$RAW/fault-$1.all" >"$RAW/rejoin-$1"
    field hold_ns "$RAW/fault-$1.all" >"$RAW/hold-$1"
    field res_ns "$RAW/fault-$1.all" >"$RAW/res-$1"
    field hold_above_control "$RAW/fault-$1.sum" >"$RAW/above-$1"
    field control_windows "$RAW/fault-$1.sum" >"$RAW/windows-$1"
    k=$(sum "$RAW/above-$1")
    n=$(sum "$RAW/windows-$1")
    row "2. fault to rejoin, $2" "$RAW/rejoin-$1" ms
    row "3. longest client round trip in it, $2" "$RAW/hold-$1" ms
    row "   most by which t1 can be late (res), $2" "$RAW/res-$1" ms
    echo "     hold longer than its fault-free control in $k of $n faults"
}

run() {
    local r rc pad out
    all=0
    echo "$LABEL"
    echo
    echo "== build =="
    ntox86_64-gcc --version | head -1
    # Says so if the tree differs from the commit. reports/ is left out: this transcript is being written there.
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    ip=$("$ROOT/scripts/deploy.sh") || { echo "TIMING FAIL: deploy"; return 1; }
    tmr_scp "$ip" "$ROOT/tests/timing/timing_target.sh" "$DEST/" >/dev/null || { echo "TIMING FAIL: copy"; return 1; }
    echo "== system =="
    tmr_ssh "$ip" "uname -a; echo \"processors: \$(pidin info | grep -c '^Processor')\""
    echo "settings: TIMING_RUNS=$RUNS TIMING_PAIRS=$PAIRS TIMING_WARMUP=$WARMUP TIMING_FAULT_RUNS=$FAULT_RUNS" \
        "TIMING_FAULTS=$FAULTS TIMING_PADS=\"$PADS\" TIMING_POLL_US=$POLL_US TIMING_SETTLE=$SETTLE" \
        "TIMING_POLL_CHECK_US=$POLL_CHECK_US"
    echo "tmr_proxy with its default settings (-d 100 -r resync -R 1000); every program at the priority it was started with"
    echo "clock: clock_gettime(CLOCK_MONOTONIC); tmr_timing checks first that successive reads advance in steps under 1 us"

    echo
    echo "== 1. the time tmr_proxy adds to one request =="
    echo "ADD to tmr_proxy with three counter_svc replicas, then ADD to one counter_svc -B alone, in turn, from one"
    echo "thread; one sample is the round trip of the first less that of the second. Per run (nanoseconds):"
    : >"$RAW/added.all"
    for r in $(seq 1 "$RUNS"); do
        tmr_ssh "$ip" "sh $DEST/timing_target.sh added $PAIRS $WARMUP" >"$RAW/added-$r.out" 2>&1
        rc=$?
        grep '^d ' "$RAW/added-$r.out" | cut -d' ' -f2 >>"$RAW/added.all"
        # Everything but the samples; tmr_timing prints no round trip, only differences.
        out=$(grep -v '^d ' "$RAW/added-$r.out")
        echo "$out" | sed "s/^/  run $r: /"
        if [ $rc -ne 0 ] || ! echo "$out" | grep -q 'valid=yes'; then
            echo "  run $r: NOT VALID (exit status $rc)"
            all=1
        fi
    done

    echo
    echo "== 2 and 3. from a replica fault to its rejoin, and the longest client round trip meanwhile =="
    echo "one load thread sends ADD to the group back to back; one replica at a time, slots 0 1 2 0 ..., gets SIGKILL;"
    echo "t0 just before kill(), t1 the end of the first read of the status device that shows the slot HEALTHY with a"
    echo "higher generation. hold: the longest round trip of the load requests that overlap [t0, t1]. res: the most by"
    echo "which t1 can be late (the span from the start of the read before it). Per run:"
    for pad in $PADS; do
        fault_runs "$pad" "$pad" "$POLL_US" "$FAULT_RUNS" "state $((8 + pad)) B"
    done
    if [ -n "$POLL_CHECK_US" ]; then
        fault_runs "check" 0 "$POLL_CHECK_US" 1 "state 8 B, polled every $POLL_CHECK_US us (check)"
    fi

    echo
    echo "== results: all runs together (nearest-rank percentiles) =="
    printf "  %-54s %6s %9s %9s %9s\n" "" count median p99 max
    row "1. time added per request by tmr_proxy" "$RAW/added.all" us
    echo "     $RUNS runs of $PAIRS pairs; samples below zero: $(awk '$1 < 0' "$RAW/added.all" | wc -l | tr -d ' ')"
    echo "     spread of 1 (us): p1=$(pct "$RAW/added.all" 1 | awk '{ printf "%.3f", $1 / 1000 }')" \
        "p25=$(pct "$RAW/added.all" 25 | awk '{ printf "%.3f", $1 / 1000 }')" \
        "p75=$(pct "$RAW/added.all" 75 | awk '{ printf "%.3f", $1 / 1000 }')" \
        "p90=$(pct "$RAW/added.all" 90 | awk '{ printf "%.3f", $1 / 1000 }')"
    for pad in $PADS; do
        fault_rows "$pad" "state $((8 + pad)) B"
    done
    if [ -n "$POLL_CHECK_US" ]; then
        fault_rows "check" "8 B, poll $POLL_CHECK_US us"
    fi
    echo "  2, 3: $FAULT_RUNS runs of $FAULTS faults for each state size, polled at most $POLL_US us apart"
    if [ $all -eq 0 ]; then
        echo "== result: VALID =="
    else
        echo "== result: NOT VALID: see the runs above =="
    fi
    return $all
}

{
    echo "Timings of Trimaran, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
echo "raw samples: ${RAW#"$ROOT"/}"
exit "$rc"
