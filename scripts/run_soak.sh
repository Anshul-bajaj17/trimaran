#!/bin/bash
# Run the fault-free soak (tests/target/soak.sh; PLAN.md stage 7) on the running VM: at least
# 100,000 requests with no fault injected, and no healthy replica taken for a faulty one.
# Everything printed is also saved as a transcript under reports/.
#
# Build first with "make", or use "make soak" which does both.
# TMR_TEST_ENV="SOAK_REQUESTS=<n> SOAK_SCRUB=<n>" changes the number of requests of part 1 (part 2
# sends half as many from each of three clients) and how often part 2 scrubs.
# TMR_REPORT_TAG=<tag> adds -<tag> to the transcript's name.
# Exit status: 0 on PASS, 1 on FAIL.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "make soak${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/soak-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"

run() {
    local ip rc
    echo "== build =="
    ntox86_64-gcc --version | head -1
    # Says so if the tree differs from the commit. reports/ is left out: this transcript is being written there.
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    ip=$("$ROOT/scripts/deploy.sh") || { echo "SOAK FAIL: deploy"; return 1; }
    [ -n "${TMR_TEST_ENV:-}" ] && echo "options: $TMR_TEST_ENV"
    tmr_ssh "$ip" "${TMR_TEST_ENV:+env $TMR_TEST_ENV }sh $DEST/soak.sh"
    rc=$?
    echo "exit status on target: $rc"
    if [ $rc -eq 0 ]; then
        echo "== result: PASS =="
        return 0
    fi
    echo "== result: FAIL =="
    return 1
}

{
    echo "Fault-free soak, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
