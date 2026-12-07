#!/bin/bash
# make demo: build, copy to the VM, and run the five scenes of the lander demo on it, drawn in this
# terminal. The terminal must be at least 100 columns by 34 rows. PLAN.md 2.10; the scenes are in
# demo/lander/demo_run.sh. On an image without the security policy the fifth scene is left out, and
# this says so at the end.
#
#   DEMO_SEED      one seed for every scene. Without it each scene flies the demo's seed for it: 1 for scenes
#                  1, 3 and 4, and for scene 2 the first seed in which the flipped bit crashes the
#                  restart-only lander within the length of a descent (README.md says why)
#   DEMO_PACE, DEMO_LATE, DEMO_DEADLINE, DEMO_HOLD, DEMO_SCENES   passed on; see demo/lander/demo_run.sh
#
# The stream of the graphical viewer is saved beside the record, as reports/demo-<date>[-<tag>].jsonl.gz
# (viewer/, PLAN.md 6.11). With DEMO_VIEW=1 (viewer/serve.py live) nothing is drawn here: the stream
# goes to standard output.
#
# Afterwards the record of the run (seed, every fault each service took, how each lander came down, the
# proxy's counters) is saved as reports/demo-<date>[-<tag>].txt, TMR_REPORT_TAG as for the tests.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/env.sh"
tmr_lock_vm "make demo${TMR_REPORT_TAG:+ ($TMR_REPORT_TAG)} $*" || exit 1

DEST="${TMR_TARGET_DIR:-/tmp/tmr}"
SEED="${DEMO_SEED:-}"
ip=$("$ROOT/scripts/deploy.sh")
env_opts=
for v in DEMO_PACE DEMO_LATE DEMO_DEADLINE DEMO_HOLD DEMO_SCENES DEMO_KILL_AT; do
    [ -n "${!v:-}" ] && env_opts="$env_opts $v='${!v}'"
done
mkdir -p "$ROOT/reports"
REPORT="$ROOT/reports/demo-$(date -u +%Y%m%d)${TMR_REPORT_TAG:+-$TMR_REPORT_TAG}.txt"
STREAM="${REPORT%.txt}.jsonl.gz"
if [ -n "${DEMO_VIEW:-}" ]; then
    # For viewer/serve.py: no terminal; the dash writes the viewer's stream to standard output instead of a
    # picture, and it is kept beside the record as well.
    ssh "${TMR_SSH_OPTS[@]}" "root@$ip" "env DEMO_JSON=-$env_opts sh $DEST/demo_run.sh $SEED" | tee "$STREAM.part"
    # The JSON lines of what was passed on are the stream; kept beside the record.
    grep -a '^{' "$STREAM.part" | gzip >"$STREAM"
    rm -f "$STREAM.part"
else
    cols=$(tput cols 2>/dev/null || echo 0)
    lines=$(tput lines 2>/dev/null || echo 0)
    if [ "$cols" -lt 100 ] || [ "$lines" -lt 34 ]; then
        echo "demo: this terminal is ${cols}x${lines}; the demo needs 100x34 or larger. Starting anyway in 3 s." >&2
        sleep 3
    fi
    ssh -t "${TMR_SSH_OPTS[@]}" "root@$ip" "${env_opts:+env$env_opts }sh $DEST/demo_run.sh $SEED"
    tmr_ssh "$ip" "cat $DEST/demo.stream.jsonl" | gzip >"$STREAM"
fi
tmr_ssh "$ip" "cat $DEST/demo.record" >"$REPORT"
grep '^demo: scene 5 is left out' "$REPORT" >&2 || true
echo "record of this run: ${REPORT#"$ROOT"/}" >&2
echo "the viewer's stream of it: ${STREAM#"$ROOT"/} (viewer/serve.py replay ${STREAM#"$ROOT"/})" >&2
