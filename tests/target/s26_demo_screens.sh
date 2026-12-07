#!/bin/sh
# S26: the demos' screens, without a terminal. Added on 25 November 2026 (PLAN.md 6.10), with the changes
# that were made after the pump demo had been watched.
#
# A scene is run by the demo's own script (pump_demo_run.sh, demo_run.sh), with its dash drawing into a
# file where the demo has a terminal. A dash writes each picture as a cursor-home sequence and 34 rows of
# 100 columns, every row but the last ending in a line feed, and the demo's script writes one line feed
# after its last scene, so the last 34 lines of the file are the last picture. The
# test reads rows of it: as they were written, with the colour sequence in front of each run of text, or
# as plain text. What a row must say is worked out from the model (pumpctl -f), not written down here.
# The last picture of every part goes into the transcript as plain text.
#
#   part 1  the pump's scenes 1 and 2, the demo's seeds. Scene 2 is the pump that ran too fast: the
#           service ordered three times the prescribed rate and the pump ended with the prescribed volume
#   part 2  the pump's scene 5, the demo's seed: the hidden flip of the prescribed volume, the scrub on
#   part 3  the pump's scene 5 with the first seed whose flip makes the service run on past three times
#           the prescription, where the simulation ends the run (the cap)
#   part 4  the lander's scenes 1 and 2
#   part 5  the lander's scene 5, where the proxy is killed and started again (tmr_proxy -k, PLAN.md
#           13.13): the PROXY's word is RESTARTED. Only on a target with the security policy
#   part 6  the lander's default scenes, with no DEMO_SCENES (decision 52, item a)
# Every scene of both demos has the row PROXY on the protected side, with one word (decision 52, item b).
# Paced at S26_PACE ms a tick (default 5); a replica the proxy restarts waits 300 ms.
#
# Passes when
#   - every scene begins by clearing the whole terminal: the dash's first bytes are cursor off, colours
#     reset, cursor home, erase the display, and there is one such sequence for every scene that was run
#   - no scene ends with a line feed after the last row of its picture, which at exactly 34 rows moved the
#     picture up by a line (question 2 of PLAN.md 6.10); the demo's script writes one line feed, after its
#     last scene
#   - part 1: the last picture does not look like a success on the left. The comparison pump's bar is red
#     and the protected pump's green; the rate row shows the highest rate the pump ran, in red, as
#     "peak <n> mL/h", with the number the model gives; the outcome is OVER-INFUSION, with the times the
#     prescribed rate under it; above the group the row PROXY, with the word RUNNING in green
#   - part 2: the list of what the proxy did has the line "r0 out: a scrub found its state differed from
#     the other two, before any answer was wrong". The comparison pump ran until its service said the
#     infusion was done: its row says FINISHED and the true amount given, in red, which is the model's
#     and is more than the over-infusion limit at which a run used to be ended; the row PROXY as in part 1
#   - part 3: the comparison pump's row says that the run was stopped at the simulation's cap, three times
#     the prescription, and the amount given is the model's; the protected pump delivered as prescribed
#   - part 4: the lander's dash clears the terminal in the same way, once for each scene, and the last
#     picture, scene 2's, names both landings and has the row PROXY with the word RUNNING in green
#   - part 5: the last picture has the row PROXY with the word RESTARTED in yellow, the group TRIPLEX
#     under it, and in the list of what the proxy did the line that three new replicas hold the state
#   - part 6: with no DEMO_SCENES the demo's script runs scenes 1 to 5 where the security policy is in
#     force, and its last caption is "Scene 5 of 5"; where it is not, scenes 1 to 4, with a line in the
#     record that says why scene 5 was left out
cd "$(dirname "$0")" || exit 2
. ./lib.sh
. ./single_dose.sh

PACE=${S26_PACE:-5}
ESC=$(printf '\033')
RED="$ESC\\[0;1;91m"
GREEN="$ESC\\[0;1;92m"
ALARM="$ESC\\[0;1;97;41m"
CLEAR="$ESC\\[?25l$ESC\\[0m$ESC\\[H$ESC\\[2J"
CR=$(printf '\r')
SHOWN="$ESC\\[0m$ESC\\[?25h"

kill_demo() {
    single_dose_stop
    slay -f -Q -s SIGKILL restarter lander_slm >/dev/null 2>&1
    slay -f -Q -s SIGKILL tmr_proxy pump_sim pump_dash dose_svc lander_sim dash guidance_svc >/dev/null 2>&1
}

# shot <output file> <demo script> <scenes> [<seed>]: those scenes of a demo, drawn into the file
shot() {
    sh_out=$1
    sh_script=$2
    sh_scenes=$3
    bounded 1200 env DEMO_SCENES="$sh_scenes" DEMO_PACE="$PACE" DEMO_HOLD=300 DEMO_LATE=300 sh "./$sh_script" $4 >"$sh_out" 2>&1
    sh_rc=$?
    [ "$sh_rc" -eq 0 ] || bad "$sh_script, scenes $sh_scenes: exit status $sh_rc"
    kill_demo
}

# row <file> <n>: row n (2 to 34) of the last picture, as the dash wrote it
row() {
    tail -34 "$1" | sed -n "$2p"
}

# picture <file>: the last picture as plain text, 34 rows
picture() {
    tail -34 "$1" | sed "1s/^.*$ESC\\[H//" | sed "s/$ESC\\[[0-9;?]*[A-Za-z]//g" | tr -d '\r'
}

# text <file> <n>: row n (1 to 34) of the last picture as plain text
text() {
    picture "$1" | sed -n "$2p"
}

show_picture() {
    echo "-- the last picture of $2, as plain text:"
    picture "$1" | sed 's/ *$//; s/^/  | /'
}

# has <description> <row as written or as text> <basic regular expression>
has() {
    if echo "$2" | grep -q "$3"; then
        ok "$1"
    else
        bad "$1: the row is '$(echo "$2" | sed "s/$ESC/<ESC>/g" | tr -d '\r' | sed 's/  */ /g')'"
    fi
}

starts_clear() {
    head -1 "$1" | grep -q "^$CLEAR"
}

# clears <file> <scenes run>: the terminal is cleared at the start of every scene
clears() {
    check "the first thing written is: cursor off, colours reset, cursor home, erase the whole display" starts_clear "$1"
    check "one such clearing for each of the $2 scenes that were run ($(grep -c "$CLEAR" "$1"))" \
        [ "$(grep -c "$CLEAR" "$1")" -eq "$2" ]
    check "no scene ends with a line feed after its picture ($(grep -c "$SHOWN$CR\$" "$1") do)" \
        [ "$(grep -c "$SHOWN$CR\$" "$1")" -eq 0 ]
    check "the script writes one line feed after its last scene" sh -c "tail -1 '$1' | grep -q '$SHOWN\$'"
}

# mval <key> <line of pumpctl -f>: a value from the model's line
mval() {
    echo "$2" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

# ml <microlitres>: millilitres with one decimal, rounded, as the screen shows a volume
ml() {
    ml_t=$((($1 + 50) / 100))
    echo "$((ml_t / 10)).$((ml_t % 10))"
}

# mlh <microlitres a tick>: millilitres an hour with one decimal, rounded (a tick is 10 s)
mlh() {
    mlh_t=$((($1 * 36 + 5) / 10))
    echo "$((mlh_t / 10)).$((mlh_t % 10))"
}

kill_leftovers
kill_demo
./pumpctl -l

SEED2=$(./pumpctl -d 2)
echo "== S26 part 1: the pump's scenes 1 and 2; in scene 2 a pump ran too fast (seed $SEED2) =="
M=$(./pumpctl -f "$SEED2" 2)
echo "-- the model: $M"
PEAK=$(mlh "$(mval max_rate_ul "$M")")
F=s26.pump12.out
shot $F pump_demo_run.sh "1 2"
show_picture $F "the pump's scene 2"
clears $F 2
check "the model: the flip of this seed over-infuses by rate and ends with the prescribed volume ($(mval outcome "$M"), $(mval max_rate_ul "$M") uL a tick, $(mval delivered_ul "$M") uL)" \
    [ "$(mval outcome "$M")" = OVER_INFUSION -a "$(mval delivered_ul "$M")" -le 52500 ]
has "the comparison pump's bar is drawn in red" "$(row $F 6)" "^[^#]*$RED#\\{40\\}"
has "the protected pump's bar is drawn in green" "$(row $F 6)" "$GREEN#\\{40\\}"
has "the highest rate stays on the screen in red: peak $PEAK mL/h" "$(row $F 8)" "${RED}peak $PEAK mL/h"
has "beside it the prescribed rate, 45.0" "$(text $F 8)" "peak $PEAK mL/h  *prescribed 45\\.0"
has "the comparison pump's state is not shown as a plain FINISHED: it is in red" "$(row $F 9)" "^[^F]*${RED}FINISHED"
has "the outcome on the left is OVER-INFUSION, white on red" "$(row $F 18)" "$ALARM OVER-INFUSION "
has "and on the right DELIVERED AS PRESCRIBED, in green" "$(row $F 18)" "${GREEN}DELIVERED AS PRESCRIBED"
has "under it: ran at 3.0 times the prescribed rate" "$(text $F 19)" "ran at 3\\.0 times the prescribed rate"
has "the proxy has its row above the group, and its word is RUNNING, in green" "$(row $F 11)" "PROXY.*${GREEN}RUNNING"

SEED5=$(./pumpctl -d 5)
echo "== S26 part 2: the pump's scene 5, the hidden flip and the scrub (seed $SEED5) =="
M=$(./pumpctl -f "$SEED5" 5)
echo "-- the model: $M"
GAVE=$(ml "$(mval delivered_ul "$M")")
F=s26.pump5.out
shot $F pump_demo_run.sh 5
show_picture $F "the pump's scene 5"
clears $F 1
has "what the proxy did has the scrub's line, in the words asked for" "$(picture $F | sed -n '23,26p')" \
    "r0 out: a scrub found its state differed from the other two, before any answer was wrong *\$"
check "the model: the service ran on past the over-infusion limit until it said the infusion was done, and no cap ended the run ($(mval delivered_ul "$M") uL, capped=$(mval capped "$M"))" \
    [ "$(mval outcome "$M")" = OVER_INFUSION -a "$(mval delivered_ul "$M")" -gt 52700 -a "$(mval capped "$M")" = 0 ]
has "the true amount given is on the screen in red: $GAVE mL of 50.0 mL" "$(row $F 5)" "$RED$GAVE mL of 50\\.0 mL"
has "the comparison pump's bar is red to its end" "$(row $F 6)" "^[^#]*$RED#\\{44\\}"
has "the comparison pump ended when its service said so: FINISHED" "$(text $F 9)" "^  PUMP  *FINISHED "
has "the outcome on the left is OVER-INFUSION" "$(row $F 18)" "$ALARM OVER-INFUSION "
has "under it the true amount: gave $GAVE mL of 50.0 mL prescribed" "$(text $F 19)" "^  gave $GAVE mL of 50\\.0 mL prescribed "
has "the protected pump delivered as prescribed" "$(row $F 18)" "${GREEN}DELIVERED AS PRESCRIBED"
has "the proxy has its row above the group, and its word is RUNNING, in green" "$(row $F 11)" "PROXY.*${GREEN}RUNNING"

echo "== S26 part 3: the pump's scene 5 with a flip that runs into the simulation's cap =="
CAPSEED=
s=1
while [ $s -le 200 ] && [ -z "$CAPSEED" ]; do
    ./pumpctl -f $s 5 | grep -q ' capped=1' && CAPSEED=$s
    s=$((s + 1))
done
if [ -z "$CAPSEED" ]; then
    bad "the model has no seed from 1 to 200 whose flip of scene 5 runs into the cap"
else
    M=$(./pumpctl -f "$CAPSEED" 5)
    echo "-- seed $CAPSEED; the model: $M"
    GAVE=$(ml "$(mval delivered_ul "$M")")
    F=s26.pumpcap.out
    shot $F pump_demo_run.sh 5 "$CAPSEED"
    show_picture $F "the pump's scene 5 with seed $CAPSEED"
    clears $F 1
    check "the model: the run was ended at three times the prescription, 150,000 uL ($(mval delivered_ul "$M") uL)" \
        [ "$(mval delivered_ul "$M")" -ge 150000 -a "$(mval delivered_ul "$M")" -lt 150200 ]
    has "the screen says that the cap was hit, in red" "$(row $F 9)" "^[^S]*${RED}STOPPED AT THE SIMULATION'S CAP"
    has "and what the cap is: 3 times the prescription" "$(text $F 10)" "^  *3 times the prescription, tick [0-9]* "
    has "the true amount given: gave $GAVE mL of 50.0 mL prescribed" "$(text $F 19)" "^  gave $GAVE mL of 50\\.0 mL prescribed "
    has "the protected pump delivered as prescribed" "$(row $F 18)" "${GREEN}DELIVERED AS PRESCRIBED"
fi

echo "== S26 part 4: the lander's scenes 1 and 2 =="
F=s26.lander12.out
shot $F demo_run.sh "1 2"
show_picture $F "the lander's scene 2"
clears $F 2
has "the last picture names both landings" "$(text $F 19)" "CRASHED at .* SOFT LANDING at "
has "the proxy has its row in this scene too, and its word is RUNNING, in green" "$(row $F 12)" "PROXY.*${GREEN}RUNNING"

echo "== S26 part 5: the lander's scene 5, the proxy killed and started again =="
if policy_in_force; then
    YELLOW="$ESC\\[0;1;93m"
    F=s26.lander5.out
    shot $F demo_run.sh 5
    show_picture $F "the lander's scene 5"
    clears $F 1
    has "the caption says which scene of how many" "$(text $F 1)" "^ Scene 5 of 5  seed "
    has "the proxy has its row, and its word is RESTARTED, in yellow" "$(row $F 12)" "PROXY.*${YELLOW}RESTARTED"
    has "the group under it is TRIPLEX, in green" "$(row $F 13)" "GROUP.*${GREEN} TRIPLEX "
    check "the list of what the proxy did says that three new replicas hold the state" \
        sh -c "tail -34 $F | grep -q '3 new replicas hold the state; old ones stopped; serving again'"
    has "what went wrong on the right: no wrong answer, and ticks without the proxy, not refusals" "$(text $F 20)" \
        "0 wrong answers; [0-9]* ticks without the proxy"
    has "faults injected: one kill on each side" "$(text $F 29)" "faults injected  *1  *1 *\$"
    rm -f demo.keep.record
else
    echo "-- no security policy is in force on this target: tmr_proxy -k does not run without one, and scene 5 is not drawn"
fi

echo "== S26 part 6: the lander's default scenes, with no DEMO_SCENES =="
F=s26.landerdefault.out
(
    unset DEMO_SCENES
    bounded 1200 env DEMO_PACE="$PACE" DEMO_HOLD=300 DEMO_LATE=300 sh ./demo_run.sh >"$F" 2>&1
)
RC=$?
check "the demo's script ran its default scenes and ended with status 0 (it was $RC)" [ "$RC" -eq 0 ]
kill_demo
echo "-- the record's first line: $(head -1 demo.record)"
if policy_in_force; then
    check "the security policy is in force, and the record names scenes 1 to 5" \
        grep -q '^demo: seeds=1:[0-9]* 2:[0-9]* 3:[0-9]* 4:[0-9]* 5:[0-9]* (scene:seed) ' demo.record
    clears $F 5
    has "the last caption says Scene 5 of 5" "$(text $F 1)" "^ Scene 5 of 5  seed "
    rm -f demo.keep.record
else
    check "no security policy is in force, and the record names scenes 1 to 4" \
        grep -q '^demo: seeds=1:[0-9]* 2:[0-9]* 3:[0-9]* 4:[0-9]* (scene:seed) ' demo.record
    check "and says why scene 5 was left out" grep -q '^demo: scene 5 is left out: no security policy is in force' demo.record
    clears $F 4
    has "the last caption says Scene 4 of 4" "$(text $F 1)" "^ Scene 4 of 4  seed "
fi

kill_demo
finish S26
