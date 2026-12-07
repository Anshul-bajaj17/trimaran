#!/bin/bash
# make viewer-test: the graphical viewer against demo records (PLAN.md 6.11), in both of its modes: as a
# replay (tests/host/test_viewer.py) and live, opened before the stream's first line
# (tests/host/test_viewer_live.py).
#
#   scripts/viewer_test.sh [<record.txt> ...]
#
# With no record named: the newest lander record (reports/demo-<date>*.txt) and the newest pump record
# (reports/demo-pump-<date>*.txt) that each have their stream beside them (the same name, .jsonl.gz).
# Newest by the time of the run, as viewer/newest.py works it out, not by the files' own times: after
# a clone those follow the names.
# Prints the failures and each record's totals; ends 0 when every record passes, 2 when there is no
# record or no browser, 1 otherwise.
set -u
cd "$(dirname "$0")/.." || exit 2

records=("$@")
if [ ${#records[@]} -eq 0 ]; then
    for demo in lander pump; do
        f=$(python3 viewer/newest.py "$demo" --record) && records+=("$f")
    done
fi
if [ ${#records[@]} -eq 0 ]; then
    echo "viewer-test: no record with a stream beside it in reports/; name one" >&2
    exit 2
fi

rc=0
for f in "${records[@]}"; do
    for t in test_viewer test_viewer_live; do
        out=$(python3 tests/host/$t.py "$f")
        r=$?
        printf '%s\n' "$out" | grep -v '^  ok:'
        if [ $r -eq 2 ]; then
            exit 2
        elif [ $r -ne 0 ]; then
            rc=1
        fi
    done
done
exit $rc
