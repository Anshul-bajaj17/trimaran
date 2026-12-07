#!/bin/bash
# make evidence: one transcript that shows the project built for QNX 8.0 and running on it
# (PLAN.md sections 8 and 12.1). It is reports/evidence-<date>[-<tag>].txt and holds:
#
#   1. the build: the commit, the QNX toolchain, and what kind of file the proxy is;
#   2. the target: uname -a, pidin info, the image's boot check if the image has one;
#   3. one protected group seen with the QNX tools while a fault is masked and repaired
#      (tests/target/evidence.sh): names, the resource manager's files, threads and what they are
#      blocked on, the status device, the operator's file, slog2info;
#   4. the whole scenario suite, S1 to S41: its summary here, its own transcript beside this one
#      (reports/target-tests-<date>-<tag>.txt, tag "evidence" or "<tag>-evidence").
#
# EVIDENCE_SUITE=0 leaves part 4 out. TMR_REPORT_TAG=<tag> adds -<tag> to the transcript's name.
# Build first with "make", or use "make evidence" which does both.
# Exit status: 0 if every check and every test passed, 1 otherwise.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "make evidence${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)}" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
mkdir -p "$ROOT/reports"
TAG="${TMR_REPORT_TAG:-}"
DAY="$(date -u +%Y%m%d)"
REPORT="$ROOT/reports/evidence-$DAY${TAG:+-$TAG}.txt"
SUITE_TAG="${TAG:+$TAG-}evidence"

run() {
    local ip rc failed=0 suite
    echo "== 1. the build =="
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    echo "QNX_HOST=${QNX_HOST#"$HOME"/}  QNX_TARGET=${QNX_TARGET#"$HOME"/}   (relative to the home directory)"
    echo "-- qcc -V (the targets this SDP builds for) --"
    qcc -V 2>&1 | head -12
    echo "-- the compiler behind qcc -Vgcc_ntox86_64 --"
    ntox86_64-gcc --version | head -1
    echo "-- the proxy as built: build/x86_64/tmr_proxy --"
    if command -v file >/dev/null 2>&1; then
        file -b "$ROOT/build/x86_64/tmr_proxy"
    fi
    ntox86_64-readelf -l "$ROOT/build/x86_64/tmr_proxy" 2>/dev/null | grep -i 'interpreter'
    ntox86_64-readelf -d "$ROOT/build/x86_64/tmr_proxy" 2>/dev/null | grep -i 'NEEDED'
    echo "-- programs built for the target --"
    (cd "$ROOT/build/x86_64" && ls -p | grep -v '/$' | grep -v '\.a$' | tr '\n' ' ')
    echo

    ip=$("$ROOT/scripts/deploy.sh") || { echo "EVIDENCE FAIL: deploy"; return 1; }
    echo "== 2 and 3. the target, and a protected group on it =="
    tmr_ssh "$ip" "sh $DEST/evidence.sh"
    rc=$?
    echo "exit status on target: $rc"
    [ $rc -eq 0 ] || failed=1

    if [ "${EVIDENCE_SUITE:-1}" != 0 ]; then
        echo "== 4. the scenario suite, S1 to S41 =="
        suite="$ROOT/reports/target-tests-$DAY-$SUITE_TAG.txt"
        TMR_REPORT_TAG="$SUITE_TAG" "$ROOT/scripts/run_target_tests.sh" >/dev/null 2>&1
        rc=$?
        echo "transcript: ${suite#"$ROOT"/}"
        sed -n '1,/^== system ==$/p' "$suite" | sed '$d'
        sed -n '/^== summary ==$/,$p' "$suite"
        echo "checks in that transcript: $(grep -c '^  ok:' "$suite") ok, $(grep -c '^  FAIL:' "$suite") failed"
        echo "exit status of the suite: $rc"
        [ $rc -eq 0 ] || failed=1
    else
        echo "== 4. the scenario suite: left out (EVIDENCE_SUITE=0) =="
    fi

    if [ $failed -eq 0 ]; then
        echo "== result: PASS =="
        return 0
    fi
    echo "== result: FAIL =="
    return 1
}

{
    echo "Evidence that the project builds for and runs on QNX 8.0, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
