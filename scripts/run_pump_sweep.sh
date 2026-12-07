#!/bin/bash
# make sweep-pump: scenes 2 to 5 of the infusion pump simulation for seeds 1 to N (default 20) in all three
# configurations, on the VM (demo/pump/sweep_pump.sh), with the transcript kept as
# reports/pump-sweep-<date>[-<tag>].txt and a table of counts at its end. Not a test: it reports what
# happened, whatever it was. PLAN.md 6.8. A simulation, not a medical device.
#
# Usage: scripts/run_pump_sweep.sh [N]         TMR_REPORT_TAG as for the tests
#
# The table, per scene and configuration: runs; how the infusions ended, in the simulation's four words
# (outcome= in pump_sim's last line, by the limits of demo/pump/pump.h, which the transcript carries in its
# "limits:" line); of the over-infusions, how many the simulation ended at its cap of three times the
# prescription (capped=1) and the most any pump gave; runs with wrong answers, and wrong answers in all
# (answers that differed from the client's oracle); alarms; restarts. A pump that over-infuses runs on
# until its service stops it, or to the cap, so its wrong answers are counted to that point.
#
# TMR_TEST_ENV="PUMP_SCENES=2" scripts/run_pump_sweep.sh 200 (and PUMP_SCENES=5) is the one-flip count behind the caption of
# scene 2.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "a sweep of the pump${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
N="${1:-20}"
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/pump-sweep-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"

table() {
    awk '
    /^pump: seed=/ {
        delete v
        for (i = 2; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
        k = v["scene"] " " v["config"]
        runs[k]++
        if (v["outcome"] == "DELIVERED_AS_PRESCRIBED") ok[k]++
        else if (v["outcome"] == "UNDER_INFUSION") under[k]++
        else if (v["outcome"] == "OVER_INFUSION") { over[k]++; if (v["capped"] == 1) capped[k]++ }
        else if (v["outcome"] == "STOPPED_WITH_ALARM") alarm[k]++
        else other[k]++
        if (v["delivered_ul"] + 0 > most[k] + 0) most[k] = v["delivered_ul"]
        if (v["wrong"] > 0) wrongruns[k]++
        wrong[k] += v["wrong"]; restarts[k] += v["restarts"]
    }
    END {
        print "| Scene | Configuration | Runs | Delivered as prescribed | Under-infusion | Over-infusion | of them ended by the cap | Most given, uL | Stopped with alarm | Runs with wrong answers | Wrong answers | Restarts |"
        print "|---|---|---|---|---|---|---|---|---|---|---|---|"
        split("tmr single bare", cfg, " ")
        name["tmr"] = "protected (tmr_proxy)"; name["single"] = "restart-only (one service, restarted if it dies)"; name["bare"] = "unprotected"
        for (sc = 1; sc <= 5; sc++) for (c = 1; c <= 3; c++) {
            k = sc " " cfg[c]
            if (!(k in runs)) continue
            printf "| %d | %s | %d | %d | %d | %d | %d | %d | %d | %d | %d | %d |\n", sc, name[cfg[c]], runs[k], ok[k], under[k], over[k], capped[k], most[k], alarm[k], wrongruns[k], wrong[k], restarts[k]
            if (other[k] > 0) printf "| %d | %s: %d runs did not end | | | | | | | | | | |\n", sc, name[cfg[c]], other[k]
        }
    }' "$1"
}

run() {
    local ip
    echo "Pump sweep on the target (a simulation), $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    ip=$("$ROOT/scripts/deploy.sh") || { echo "SWEEP FAILED: deploy"; return 1; }
    tmr_ssh "$ip" "${TMR_TEST_ENV:+env $TMR_TEST_ENV }sh $DEST/sweep_pump.sh $N"
}

run 2>&1 | tee "$REPORT"
if ! grep -q '^pump sweep: done' "$REPORT"; then
    echo "SWEEP FAILED: it did not finish" | tee -a "$REPORT"
    exit 1
fi
{
    echo
    echo "== counts, seeds 1 to $N =="
    table "$REPORT"
    echo
    echo "The four words are the simulation's, by these limits (demo/pump/pump.h); run_capped_at_ul is the cap:"
    grep -m1 '^limits: ' "$REPORT"
} | tee -a "$REPORT"
echo "transcript: ${REPORT#"$ROOT"/}"
