#!/bin/bash
# Stage 0 acceptance test.
#
# Cross-builds tests/stage0/hello.c with qcc, copies it to the running QEMU VM
# over ssh, runs it there, and checks for "STAGE0 PASS". Everything printed is
# also saved as a transcript under reports/.
#
# Needs the VM to be running already (scripts/vm-run.sh in another terminal).
# Exit status: 0 on PASS, 1 on FAIL.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "scripts/stage0.sh${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

mkdir -p "$ROOT/reports" "$ROOT/build/x86_64/stage0"
REPORT="$ROOT/reports/stage0-$(date -u +%Y%m%d).txt"

run() {
    echo "== toolchain =="
    echo "QNX_HOST=$QNX_HOST"
    echo "QNX_TARGET=$QNX_TARGET"
    qcc -V 2>&1 | grep -E 'ntox86_64' | sed 's/^[[:space:]]*/  /'
    ntox86_64-gcc --version | head -1

    echo "== build =="
    echo "qcc -Vgcc_ntox86_64 -std=c11 -D_QNX_SOURCE -Wall -Wextra -Werror -g tests/stage0/hello.c"
    qcc -Vgcc_ntox86_64 -std=c11 -D_QNX_SOURCE -Wall -Wextra -Werror -g \
        -o "$ROOT/build/x86_64/stage0/hello" "$ROOT/tests/stage0/hello.c" || { echo "STAGE0 FAIL: build"; return 1; }
    file "$ROOT/build/x86_64/stage0/hello" | sed "s|$ROOT/||"

    echo "== target =="
    local ip
    ip=$(tmr_vm_ip) || { echo "STAGE0 FAIL: VM not reachable (is scripts/vm-run.sh running?)"; return 1; }
    echo "VM address: $ip"
    tmr_ssh "$ip" uname -a || { echo "STAGE0 FAIL: ssh"; return 1; }

    echo "== deploy and run =="
    tmr_scp "$ip" "$ROOT/build/x86_64/stage0/hello" /tmp/ || { echo "STAGE0 FAIL: scp"; return 1; }
    local out
    out=$(tmr_ssh "$ip" /tmp/hello)
    local rc=$?
    echo "$out"
    echo "exit status on target: $rc"
    if [ $rc -eq 0 ] && echo "$out" | grep -q '^STAGE0 PASS$'; then
        echo "== result: PASS =="
        return 0
    fi
    echo "== result: FAIL =="
    return 1
}

{
    echo "Stage 0 acceptance test, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
