#!/bin/bash
# Run the milestone M1 acceptance test (tests/target/m1_kill_one.sh) on the
# running VM. Everything printed is also saved as a transcript under reports/.
#
# Build first with "make", or use "make m1" which does both.
# TMR_REPORT_TAG=<tag> adds -<tag> to the transcript's name.
# Exit status: 0 on PASS, 1 on FAIL.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "make m1${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/m1-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"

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
    ip=$("$ROOT/scripts/deploy.sh") || { echo "M1 FAIL: deploy"; return 1; }
    tmr_ssh "$ip" "sh $DEST/m1_kill_one.sh"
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
    echo "M1 acceptance test, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
