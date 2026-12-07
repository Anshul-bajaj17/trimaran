# Fault campaign: seeds 1 to 200

Written by `scripts/campaign_report.py` from the transcript of `make campaign` (`demo/lander/campaign.sh` on the target). PLAN.md 7.4.

- Run: 2026-11-28 07:14:42 UTC
- Code: commit f0dac82
- Target: `QNX tmr-qemu 8.0.0 2026/10/30-09:10:05EDT x86pc x86_64`
- Settings, not results: seeds 1 to 200, pace_ms=5, scrub_every=10; the proxy's deadlines are its defaults

Every number below is a count. Nothing was timed. For each seed three landers flew at once, the same program with the same seed, and the guidance of each was given the same faults, drawn from the seed alone: one to three faults per run; each a flipped bit of the state, a flipped bit of one reply, a crash or a hang; the tick drawn from 20 to 419, the slot from the three, and the bit from all 128 bits of the state (or of the reply). Nothing was chosen so as to make a fault matter.

Words used here:

- Soft landing, hard landing, crash: the simulator's word for the touchdown, by its two limits (`demo/lander/lander.h`, printed by `faultctl -l` into the transcript). Soft: at up to 2.0 m/s. Hard: faster than that and at up to 5.0 m/s, which the lander survives. Crash: faster than that.
- Landing on the backup law: a landing, soft or hard, whose last tick was flown by the client's built-in backup law, because guidance did not answer.
- Wrong answer delivered: an answer the client received that differs from the answer of the fault-free guidance the client carries as its oracle.
- Request refused: a tick for which the client got no answer from guidance (an error, a refusal by the proxy, or no reply within its watchdog).
- A flip that is harmless on its own: injected alone into a descent of the same seed with no other fault, it changes no answer. That is worked out in the host model (`flip_alone()`), for every flip of every plan.

## The fault schedule

| | Count |
|---|---|
| Runs (seeds) | 200 |
| Runs with one, two, three faults | 58, 65, 77 |
| Faults planned | 419 |
| of them: flipped bit of the state | 104 |
| of them: flipped bit of one reply | 101 |
| of them: crash | 105 |
| of them: hang | 109 |
| Flips of the state that are harmless on their own | 59 of 104 |

The state of the guidance service is 16 bytes, four fields of 32 bits (`demo/lander/lander.h`). The flips by the field they were drawn for:

| Field of the state | Flips planned | Harmless on their own |
|---|---|---|
| the last tick answered (bits 0 to 31) | 26 | 26 |
| the flight phase (bits 32 to 63) | 27 | 27 |
| the filtered altitude (bits 64 to 95) | 30 | 6 |
| the integral term (bits 96 to 127) | 21 | 0 |

Every request writes the tick and the phase anew (`guid_step()` in `demo/lander/lander_model.c`), so a bit flipped there is gone with the next request; a bit of the filtered altitude or of the integral term stays.

The schedule is the same for all three configurations. A planned fault strikes only if a service is alive to handle the request of its tick: a fault planned for a tick after the landing strikes nothing, and neither does one planned for a service that has crashed or hung and was not started again.

## Outcomes by configuration

| | Protected (tmr_proxy) | Restart-only (one service, restarted if it dies) | Unprotected |
|---|---|---|---|
| Runs | 200 | 200 | 200 |
| Faults that struck | 412 | 358 | 292 |
| of them: flipped bits of the state | 103 | 90 | 72 |
| of them: flipped bits of a reply | 99 | 85 | 65 |
| of them: crashes | 103 | 87 | 78 |
| of them: hangs | 107 | 96 | 77 |
| Soft landings | 194 | 95 | 38 |
| Hard landings | 6 | 97 | 155 |
| Crashes | 0 | 8 | 7 |
| Landings on the backup law (soft or hard) | 6 | 96 | 155 |
| Runs that did not come down | 0 | 0 | 0 |
| Runs with a wrong answer delivered | 0 | 135 | 75 |
| Wrong answers delivered | 0 | 32995 | 12897 |
| Runs with a request refused | 6 | 155 | 155 |
| Requests refused | 842 | 14345 | 26435 |
| Runs that flew the trajectory of the fault-free descent | 194 | 23 | 22 |
| Restarts (replicas the proxy brought back; restarts of the single service) | 345 | 87 | 0 |

## The protected group, from the proxy's own counters

| | Count |
|---|---|
| Replicas taken out of the vote as faulty | 358 |
| of them masked: the two others answered | 351 |
| found by the vote on an answer | 138 |
| found by the request deadline | 107 |
| found by the death of the process | 103 |
| found by the state scrub | 10 |
| Replicas brought back with the state of the two others (resyncs completed) | 345 |
| Resyncs given up | 1 |
| Scrubs completed | 9236 |
| Runs that ended in TRIPLEX, DUPLEX, SAFE_STOP | 194, 0, 6 |
| Requests on which no two replicas agreed, refused | 6 |
| Requests refused in SAFE_STOP | 836 |
| Runs in which the lander's count of refused requests equals the proxy's | 200 of 200 |
| Runs in which the proxy ended itself (`fatal`) | 0 |

## Runs with exactly one fault, by kind

With one fault in a run, what happened can be put down to that fault. "Found by" is the proxy's route for the replica it took out, for the protected group only.

| The one fault | Runs | Configuration | Struck | Soft landings | Hard landings | Crashes | Landings on the backup law | Wrong answers | Requests refused | Found by vote, deadline, death, scrub |
|---|---|---|---|---|---|---|---|---|---|---|
| flip, harmless on its own | 4 | Protected (tmr_proxy) | 4 | 4 | 0 | 0 | 0 | 0 | 0 | 0, 0, 0, 0 |
| flip, harmless on its own | 4 | Restart-only (one service, restarted if it dies) | 4 | 4 | 0 | 0 | 0 | 0 | 0 |  |
| flip, harmless on its own | 4 | Unprotected | 4 | 4 | 0 | 0 | 0 | 0 | 0 |  |
| flip, not harmless on its own | 1 | Protected (tmr_proxy) | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 1, 0, 0, 0 |
| flip, not harmless on its own | 1 | Restart-only (one service, restarted if it dies) | 1 | 0 | 0 | 1 | 0 | 406 | 0 |  |
| flip, not harmless on its own | 1 | Unprotected | 1 | 0 | 0 | 1 | 0 | 406 | 0 |  |
| flipped bit of one reply | 15 | Protected (tmr_proxy) | 15 | 15 | 0 | 0 | 0 | 0 | 0 | 15, 0, 0, 0 |
| flipped bit of one reply | 15 | Restart-only (one service, restarted if it dies) | 15 | 15 | 0 | 0 | 0 | 15 | 0 |  |
| flipped bit of one reply | 15 | Unprotected | 15 | 15 | 0 | 0 | 0 | 15 | 0 |  |
| crash | 12 | Protected (tmr_proxy) | 12 | 12 | 0 | 0 | 0 | 0 | 0 | 0, 0, 12, 0 |
| crash | 12 | Restart-only (one service, restarted if it dies) | 12 | 12 | 0 | 0 | 0 | 3372 | 27 |  |
| crash | 12 | Unprotected | 12 | 0 | 12 | 0 | 12 | 0 | 1835 |  |
| hang | 26 | Protected (tmr_proxy) | 26 | 26 | 0 | 0 | 0 | 0 | 0 | 0, 26, 0, 0 |
| hang | 26 | Restart-only (one service, restarted if it dies) | 26 | 0 | 26 | 0 | 26 | 0 | 3877 |  |
| hang | 26 | Unprotected | 26 | 0 | 26 | 0 | 26 | 0 | 3877 |  |

## Rows that are not what was hoped for

- Protected runs that delivered a wrong answer: 0. Seeds: none. The proxy's rule is that this number is 0: it never passes on an answer that two replicas did not give.
- Protected runs that refused a request: 6. Seeds: 32, 37, 98, 104, 135, 153. These are runs in which a second fault came while the first was still being repaired, or two faults struck the same request: fewer than two replicas were left to agree, the proxy refused instead of guessing, and the lander flew by its backup law, which lands hard.
- Protected runs that did not end in a soft landing: 6. Seeds: 32, 37, 98, 104, 135, 153. Of them crashed: 0 (seeds: none).
- Protected (tmr_proxy): runs in which fewer faults struck than were planned: 7; in which none struck: 0.
- Restart-only (one service, restarted if it dies): runs in which fewer faults struck than were planned: 45; in which none struck: 0.
- Unprotected: runs in which fewer faults struck than were planned: 93; in which none struck: 0.
- Runs in which a lander did not come down within the runner's limit: 0.
- Runs whose only faults are flips that are harmless on their own: 4, with 4 such flips. In them the unprotected lander took 0 wrong answers and the restart-only lander 0. In the protected group 4 of these flips struck a replica; the scrub found 0, the vote found 0, and 4 were found by neither. The scrub compared the three states throughout those runs and found them equal every time, so those bits were no longer in the state.
- In the protected group 103 flipped bits of the state and 99 flipped bits of a reply struck, 202 in all. The vote found 138 replicas by an answer that differed and the scrub found 10 by a state that differed, before any answer did. The others are flips that changed no answer and were gone from the state before a scrub compared it, and faults that struck a replica that was taken out for another reason first.

## Repeating it

`make campaign` runs seeds 1 to 200; `scripts/run_campaign.sh <first> <last>` any range. The plan of a seed, and which of its flips are harmless on their own, come from the seed alone and are the same in every run. What a run makes of two faults that come close together can depend on whether the second finds the first already repaired, which is a matter of what the machine was doing; the table of the runs with one fault does not have that dependence. One row per seed and configuration is in the CSV beside this file.
