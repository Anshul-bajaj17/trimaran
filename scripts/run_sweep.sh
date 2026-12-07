#!/bin/bash
# make sweep: scenes 2 to 4 of the lander demo for seeds 1 to N (default 20) in all three configurations,
# on the VM (demo/lander/sweep_scenes.sh), with the transcript kept as reports/scene-sweep-<date>[-<tag>].txt
# and a table of counts at its end. Not a test: it reports what happened, whatever it was. PLAN.md 6.5.
#
# Usage: scripts/run_sweep.sh [N]         TMR_REPORT_TAG as for the tests
#
# The table, per scene and configuration:
#   runs
#   soft landings, hard landings, crashes    the simulator's own word for each touchdown (landing= in its
#                          last line). The two limits are defined once, in demo/lander/lander.h; the
#                          transcript carries them in its "limits:" line and the table repeats that line
#   landings on the backup law   landings, soft or hard, whose last tick was flown by the backup law
#   runs with wrong answers, and wrong answers in all (answers that differed from the client's oracle)
#   ticks without an answer in all, restarts in all
#
# TMR_TEST_ENV="SWEEP_SCENES=2" scripts/run_sweep.sh 200 is the one-flip count behind the demo's caption of
# scene 2.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "a sweep of the lander${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
N="${1:-20}"
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/scene-sweep-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"

table() {
    awk '
    /^sweep: seed=/ {
        delete v
        for (i = 2; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
        k = v["scene"] " " v["config"]
        runs[k]++
        if (v["landing"] == "SOFT_LANDING") soft[k]++
        else if (v["landing"] == "HARD_LANDING") hard[k]++
        else if (v["landing"] == "CRASHED") crashed[k]++
        else other[k]++
        if ((v["landing"] == "SOFT_LANDING" || v["landing"] == "HARD_LANDING") && v["law"] == "backup") backup[k]++
        if (v["wrong"] > 0) wrongruns[k]++
        wrong[k] += v["wrong"]; refused[k] += v["refused"]; restarts[k] += v["restarts"]
    }
    END {
        print "| Scene | Configuration | Runs | Soft landings | Hard landings | Crashes | Landings on the backup law | Runs with wrong answers | Wrong answers | Ticks without an answer | Restarts |"
        print "|---|---|---|---|---|---|---|---|---|---|---|"
        split("tmr single bare", cfg, " ")
        name["tmr"] = "protected (tmr_proxy)"; name["single"] = "restart-only (one service, restarted if it dies)"; name["bare"] = "unprotected"
        for (sc = 2; sc <= 4; sc++) for (c = 1; c <= 3; c++) {
            k = sc " " cfg[c]
            if (!(k in runs)) continue
            printf "| %d | %s | %d | %d | %d | %d | %d | %d | %d | %d | %d |\n", sc, name[cfg[c]], runs[k], soft[k], hard[k], crashed[k], backup[k], wrongruns[k], wrong[k], refused[k], restarts[k]
            if (other[k] > 0) printf "| %d | %s: %d runs did not come down | | | | | | | | | |\n", sc, name[cfg[c]], other[k]
        }
    }' "$1"
}

run() {
    local ip
    echo "Scene sweep on the target, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    ip=$("$ROOT/scripts/deploy.sh") || { echo "SWEEP FAILED: deploy"; return 1; }
    tmr_ssh "$ip" "${TMR_TEST_ENV:+env $TMR_TEST_ENV }sh $DEST/sweep_scenes.sh $N"
}

run 2>&1 | tee "$REPORT"
if ! grep -q '^sweep: done' "$REPORT"; then
    echo "SWEEP FAILED: it did not finish" | tee -a "$REPORT"
    exit 1
fi
{
    echo
    echo "== counts, seeds 1 to $N =="
    table "$REPORT"
    echo
    echo "Soft landing, hard landing and crash are the simulator's words, by these limits (demo/lander/lander.h):"
    grep -m1 '^limits: ' "$REPORT"
} | tee -a "$REPORT"
echo "transcript: ${REPORT#"$ROOT"/}"
