#!/bin/bash
# Run the scenario tests (tests/target/run_all.sh) on the running VM.
# Everything printed is also saved as a transcript under reports/.
#
# Usage: scripts/run_target_tests.sh [test ...]    default: all of them
# Build first with "make", or use "make target-test" which does both.
# TMR_TEST_ENV="NAME=value ..." sets options of the test scripts on the target,
# for example TMR_TEST_ENV="S18_ROUNDS=40" or TMR_TEST_ENV="S14_ONLY=drain".
# The transcript is reports/target-tests-<date>.txt. Set TMR_REPORT_TAG=<tag>
# to get reports/target-tests-<date>-<tag>.txt and leave an earlier one alone.
# Exit status: 0 if every test passed, 1 otherwise.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "the target tests${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/target-tests-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"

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
    ip=$("$ROOT/scripts/deploy.sh") || { echo "TARGET TESTS FAIL: deploy"; return 1; }
    [ -n "${TMR_TEST_ENV:-}" ] && echo "options: $TMR_TEST_ENV"
    tmr_ssh "$ip" "${TMR_TEST_ENV:+env $TMR_TEST_ENV }sh $DEST/run_all.sh $*"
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
    echo "Scenario tests on the target, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run "$@"
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
