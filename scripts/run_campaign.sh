#!/bin/bash
# make campaign: the seeded fault campaign (PLAN.md 7.4) on the VM, unattended. For every seed, three landers
# fly at once with the same seed and the same faults: protected by tmr_proxy, restart-only (one service, restarted if it dies), and
# unprotected (demo/lander/campaign.sh). Not a test: it reports what happened, whatever it was.
#
# Usage: scripts/run_campaign.sh [<first seed> <last seed>]     default 1 200; TMR_REPORT_TAG as for the tests
#        TMR_TEST_ENV="CAMPAIGN_PACE=<ms per tick> CAMPAIGN_SCRUB=<requests between scrubs>" changes the settings
#
# Writes, in reports/:
#   campaign-<date>[-<tag>].txt   the transcript: one "plan:" line and three "campaign:" lines per seed
#   campaign-<date>[-<tag>].csv   one row per seed and configuration
#   campaign-<date>[-<tag>].md    the report: counts only (scripts/campaign_report.py)
# Exit status: 0 if the campaign finished and no protected run delivered a wrong answer; 1 otherwise.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh" || exit 1
tmr_lock_vm "make campaign${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
FIRST="${1:-1}"
LAST="${2:-200}"
mkdir -p "$ROOT/reports"
BASE="$ROOT/reports/campaign-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}"

run() {
    local ip
    echo "Campaign on the target, $(date -u +'%Y-%m-%d %H:%M:%S UTC')"
    if [ -n "$(git -C "$ROOT" status --porcelain -- . ':!reports' 2>/dev/null)" ]; then
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) with uncommitted changes"
    else
        echo "commit: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"
    fi
    ip=$("$ROOT/scripts/deploy.sh") || { echo "CAMPAIGN FAILED: deploy"; return 1; }
    tmr_ssh "$ip" "${TMR_TEST_ENV:+env $TMR_TEST_ENV }sh $DEST/campaign.sh $FIRST $LAST"
}

# The transcript is long, and every line of it is in the file: on the terminal only the progress is shown.
run 2>&1 | tee "$BASE.txt" | grep --line-buffered -v '^plan: \|^campaign: seed=.* config=\(single\|bare\) '
python3 "$ROOT/scripts/campaign_report.py" "$BASE.txt" "$BASE.csv" "$BASE.md"
rc=$?
if [ "$rc" -eq 2 ]; then
    echo "CAMPAIGN FAILED: it did not finish"
    exit 1
fi
echo "transcript: ${BASE#"$ROOT"/}.txt"
echo "rows:       ${BASE#"$ROOT"/}.csv"
echo "report:     ${BASE#"$ROOT"/}.md"
if [ "$rc" -ne 0 ]; then
    echo "CAMPAIGN: a protected run delivered a wrong answer; see the report"
    exit 1
fi
exit 0
