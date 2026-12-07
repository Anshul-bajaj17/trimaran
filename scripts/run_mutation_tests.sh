#!/bin/bash
# Mutation test: does a test notice each planted defect? From the build host:
# make mutation-test
#
# tests/mutations/ holds one patch per defect, and a list, MANIFEST, that
# names for each patch the test that is aimed at it. This script takes the
# patches in turn. For each one it
#   - copies the tree as it is now (tracked files and new ones, no build
#     output) into a temporary directory; the working tree is never patched
#   - applies the patch to the copy, builds it and deploys it to the VM
#   - runs the tests named for the patch, which must FAIL
# A defect whose tests all pass has survived, and the run fails. The run
# also fails if a patch no longer applies, if the code with the patch does
# not build, if a test does not finish, if the output lacks a line the list
# asks for, or if a patch and the list do not match one to one.
#
# Before the patches, the same tests are run on the unchanged code and must
# pass: a test that fails anyway shows nothing. At the end the unchanged
# code is built and deployed again, so the VM is left as "make deploy"
# leaves it.
#
# Usage: scripts/run_mutation_tests.sh [patch ...]   default: every patch
#        a patch is named as in the list, without ".patch"
# Everything printed is also saved as reports/mutation-tests-<date>.txt;
# TMR_REPORT_TAG=<tag> adds -<tag> to that name.
# Exit status: 0 if every defect was caught, 1 otherwise.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
MUT="$ROOT/tests/mutations"
LIMIT="${TMR_MUTATION_LIMIT:-1200}" # seconds for the tests of one patch; they have their own, shorter limits
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/mutation-tests-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/tmr-mutation.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
tmr_lock_vm "make mutation-test $*" || exit 1

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# The list: patch | tests | options for the tests | a line the output must have | what the defect is
NAMES=()
declare -A TESTS OPTS WANT WHAT
while IFS='|' read -r f_name f_tests f_opts f_want f_what; do
    f_name=$(trim "$f_name")
    case "$f_name" in '' | '#'*) continue ;; esac
    NAMES+=("$f_name")
    TESTS[$f_name]=$(trim "$f_tests")
    OPTS[$f_name]=$(trim "${f_opts:-}")
    WANT[$f_name]=$(trim "${f_want:-}")
    WHAT[$f_name]=$(trim "${f_what:-}")
done <"$MUT/MANIFEST"

# copy_tree <dir>: the tree as it is now, without build output and without what git ignores
copy_tree() {
    rm -rf "$1" && mkdir -p "$1" || return 1
    (cd "$ROOT" && git ls-files -co --exclude-standard -z | tar -cf - --ignore-failed-read --null -T - 2>/dev/null) \
        | tar -xf - -C "$1"
}

target_clean() {
    tmr_ssh "$1" 'slay -f -Q -s SIGKILL tmr_proxy counter_client counter_svc prio_check edge_client ctl_client >/dev/null 2>&1; true' </dev/null
}

# run_tests <ip> <output file> <options> <tests...>: runs them on the target; the status is run_all.sh's,
# or 124 if they did not finish in time
run_tests() {
    local ip="$1" out="$2" opts="$3"
    shift 3
    timeout "$LIMIT" ssh "${TMR_SSH_OPTS[@]}" "root@$ip" "${opts:+env $opts }sh $DEST/run_all.sh $*" </dev/null >"$out" 2>&1
}

run() {
    local ip rc name failed=0 selected=()
    local -A seen

    echo "== build =="
    ntox86_64-gcc --version | head -1
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi

    # The patches and the list must match one to one.
    for f in "$MUT"/*.patch; do
        name=$(basename "$f" .patch)
        [ -n "${TESTS[$name]:-}" ] || { echo "MUTATION TEST FAIL: $name.patch has no line with tests in tests/mutations/MANIFEST"; return 1; }
    done
    for name in "${NAMES[@]}"; do
        [ -f "$MUT/$name.patch" ] || { echo "MUTATION TEST FAIL: tests/mutations/MANIFEST names $name, and there is no $name.patch"; return 1; }
    done
    if [ $# -gt 0 ]; then
        for name in "$@"; do
            name=${name%.patch}
            [ -n "${TESTS[$name]:-}" ] || { echo "MUTATION TEST FAIL: no patch named $name"; return 1; }
            selected+=("$name")
        done
    else
        selected=("${NAMES[@]}")
    fi
    ip=$(tmr_vm_ip) || { echo "MUTATION TEST FAIL: the VM is not reachable"; return 1; }

    echo "== the unchanged code: the tests that are aimed at the defects must pass =="
    copy_tree "$WORK/clean" || { echo "MUTATION TEST FAIL: cannot copy the tree"; return 1; }
    make -C "$WORK/clean" all >"$WORK/clean.build.log" 2>&1 || { tail -20 "$WORK/clean.build.log"; echo "MUTATION TEST FAIL: the unchanged code does not build"; return 1; }
    target_clean "$ip"
    "$WORK/clean/scripts/deploy.sh" >/dev/null || { echo "MUTATION TEST FAIL: deploy"; return 1; }
    for name in "${selected[@]}"; do
        local key="${OPTS[$name]} ${TESTS[$name]}"
        [ -n "${seen[$key]:-}" ] && continue
        seen[$key]=1
        # shellcheck disable=SC2086
        run_tests "$ip" "$WORK/clean.run.log" "${OPTS[$name]}" ${TESTS[$name]}
        rc=$?
        target_clean "$ip"
        if [ $rc -eq 0 ]; then
            echo "  pass  ${TESTS[$name]}${OPTS[$name]:+ ($(echo ${OPTS[$name]}))}: $(grep -c '^  ok: ' "$WORK/clean.run.log") checks, none failed"
        else
            cat "$WORK/clean.run.log"
            echo "MUTATION TEST FAIL: ${TESTS[$name]}${OPTS[$name]:+ (${OPTS[$name]})} does not pass on the unchanged code (status $rc)"
            return 1
        fi
    done

    for name in "${selected[@]}"; do
        local verdict="" checks
        echo "== $name: ${WHAT[$name]} =="
        echo "tests: ${TESTS[$name]}${OPTS[$name]:+   options: ${OPTS[$name]}}${WANT[$name]:+   the output must have a line matching: ${WANT[$name]}}"
        copy_tree "$WORK/mutant" || { echo "MUTATION TEST FAIL: cannot copy the tree"; return 1; }
        if ! (cd "$WORK/mutant" && git apply --whitespace=nowarn "$MUT/$name.patch") 2>"$WORK/apply.log"; then
            sed 's/^/  /' "$WORK/apply.log"
            verdict="DOES NOT APPLY: the code has changed under the patch; the patch must be made again"
        elif ! make -C "$WORK/mutant" all >"$WORK/mutant.build.log" 2>&1; then
            grep -E 'error' "$WORK/mutant.build.log" | head -5 | sed 's/^/  /'
            verdict="DOES NOT BUILD: the code with the patch is not a program, so no test was run"
        else
            target_clean "$ip"
            if ! "$WORK/mutant/scripts/deploy.sh" >/dev/null; then
                echo "MUTATION TEST FAIL: deploy"
                return 1
            fi
            # shellcheck disable=SC2086
            run_tests "$ip" "$WORK/mutant.run.log" "${OPTS[$name]}" ${TESTS[$name]}
            rc=$?
            target_clean "$ip"
            checks=$(grep -c '^  FAIL: ' "$WORK/mutant.run.log")
            # What the tests said: the failed checks and the verdict of each script.
            grep -E '^  FAIL: |^(S[0-9]+M?|M1) (PASS|FAIL)$|^  (PASS|FAIL)  |^tmr_proxy: fatal' "$WORK/mutant.run.log" | cut -c1-300 | sed 's/^/  | /'
            if [ $rc -eq 124 ]; then
                verdict="DID NOT FINISH in $LIMIT s: a test must fail, not wait for ever"
            elif [ $rc -eq 0 ]; then
                verdict="SURVIVED: every test named for it passed"
            elif ! grep -q '^  FAIL  ' "$WORK/mutant.run.log"; then
                verdict="NO VERDICT: the tests ended with status $rc and reported no failed test"
            elif [ -n "${WANT[$name]}" ] && ! grep -E -q "${WANT[$name]}" "$WORK/mutant.run.log"; then
                verdict="CAUGHT, but the output has no line matching '${WANT[$name]}'"
            else
                echo "  caught    $name: $checks failed checks in$(grep '^  FAIL  ' "$WORK/mutant.run.log" | sed 's/^  FAIL  / /' | tr -d '\n')"
                RESULTS+=("  caught    $name   by$(grep '^  FAIL  ' "$WORK/mutant.run.log" | sed 's/^  FAIL  / /' | tr -d '\n') ($checks failed checks)")
                continue
            fi
        fi
        echo "  NOT CAUGHT $name: $verdict"
        RESULTS+=("  NOT CAUGHT $name: $verdict")
        failed=1
    done

    echo "== the unchanged code is built and deployed again =="
    target_clean "$ip"
    if (cd "$ROOT" && make all >"$WORK/restore.build.log" 2>&1 && scripts/deploy.sh >/dev/null); then
        echo "done"
    else
        echo "MUTATION TEST FAIL: could not build and deploy the unchanged code again"
        failed=1
    fi

    echo "== summary =="
    printf '%s\n' "${RESULTS[@]}"
    if [ $failed -eq 0 ]; then
        echo "ALL ${#RESULTS[@]} DEFECTS CAUGHT"
        echo "== result: PASS =="
        return 0
    fi
    echo "== result: FAIL =="
    return 1
}

RESULTS=()
{
    echo "Mutation test, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    run "$@"
} 2>&1 | tee "$REPORT"
rc=${PIPESTATUS[0]}
echo "transcript: ${REPORT#"$ROOT"/}"
exit "$rc"
