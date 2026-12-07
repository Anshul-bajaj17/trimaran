#!/bin/sh
# Runs the scenario tests on the QNX target and prints a summary.
# From the build host: make target-test
#
# usage: run_all.sh [test ...]     default: every test: S1 to S41 and S2M
# Each test leaves its logs next to the programs, named after the test.
# Exit status: 0 if every test passed.
cd "$(dirname "$0")" || exit 2

TESTS=${*:-"s01_no_faults s02_kill_one s02m_kill_mid_request s03_freeze s04_corrupt_reply s05_state_bit_flip s06_fault_during_resync s07_two_faults s08_priority s09_client_edges s10_multi_priority s11_restart_budget s12_faults_under_load s13_status_device s14_resync_step_faults s15_requests_during_resync s16_no_state_contract s17_state_contract s18_random_faults s19_replica_direct_access s20_stop_in_flight s21_guard_quiet s22_lander_scenes s23_state_scrub s24_operator_ctl s25_pump_scenes s26_demo_screens s27_not_root s28_policy s29_proxy_killed s30_takeover s31_takeover_faults s32_takeover_access s33_random_proxy_kills s34_deadline_without_k s35_long_names s36_ping_magic s37_guard_limit s38_resync_default s39_priority_bound s40_takeover_stops_old s41_scrub_duplex"}

echo "== system =="
uname -a
PASSED=
FAILED=
for T in $TESTS; do
    if sh "./$T.sh"; then
        PASSED="$PASSED $T"
    else
        FAILED="$FAILED $T"
    fi
done

echo "== summary =="
for T in $PASSED; do
    echo "  PASS  $T"
done
for T in $FAILED; do
    echo "  FAIL  $T"
done
if [ -z "$FAILED" ]; then
    echo "ALL PASS"
    exit 0
fi
echo "SOME FAILED"
exit 1
