# Timings of Trimaran

**Measured on QNX 8.0 under QEMU, on a Windows laptop under WSL 2. Not representative of hardware.**

Three timings of this project's own software: `tmr_proxy` with three replicas of `counter_svc`, which
gives and takes its state through `libtmr_replica`. They were taken from outside, by a client program of
our own, `tests/timing/tmr_timing.c`; nothing under `src/`, `include/` or `demo/counter/` was changed to
take them. The figures below are from one run of `make timing` at commit `f0dac82`, and its transcript is
[reports/timing-20261128-f0dac82.txt](reports/timing-20261128-f0dac82.txt).

| Figure | State of `counter_svc` | Samples | Median | 99th percentile | Maximum |
|---|---|---|---|---|---|
| 1. Time `tmr_proxy` adds to one request | 8 bytes | 100,000 pairs (10 runs of 10,000) | 38.1 µs | 173.4 µs | 1,943.1 µs |
| 2. Replica fault to rejoin | 8 bytes | 600 faults (3 runs of 200) | 12.47 ms | 13.37 ms | 17.76 ms |
| 2. Replica fault to rejoin | 16,392 bytes | 600 faults (3 runs of 200) | 12.74 ms | 13.86 ms | 14.70 ms |
| 2. Replica fault to rejoin | 65,536 bytes | 600 faults (3 runs of 200) | 13.53 ms | 13.95 ms | 20.58 ms |
| 3. Longest client round trip between fault and rejoin | 8 bytes | 600 faults | 0.29 ms | 0.60 ms | 5.35 ms |
| 3. Longest client round trip between fault and rejoin | 16,392 bytes | 600 faults | 0.55 ms | 0.88 ms | 1.50 ms |
| 3. Longest client round trip between fault and rejoin | 65,536 bytes | 600 faults | 1.41 ms | 1.67 ms | 2.24 ms |

Percentiles are by nearest rank over all the runs of a row together: the p-th percentile of n sorted
samples is the sample at rank ceil(p·n/100), and the median is the 50th percentile. With 600 samples
the 99th percentile is the 594th, and the maximum is a single fault.

Read the rows of figure 3 together with the check under "How far figure 3 can be trusted": at 8 bytes
the longest round trip in a fault window is no longer than in a window of the same size with no fault,
in about one fault in five.

## What each figure is

**1. The time `tmr_proxy` adds to one request.** One thread of `tmr_timing` sends an ADD request to the
group `timing` (a `tmr_proxy` with three `counter_svc` replicas), then the same ADD to `timing.direct`
(one `counter_svc -B` running alone, without a proxy), then again to the group, and so on: A, B, A, B.
Sample i is the round trip of the i-th request to the group less the round trip of the i-th request to
the lone service. Because the two halves of a pair are sent one right after the other from the same
thread, whatever drifts on the machine over a run strikes both alike. The figure is the median, 99th
percentile and maximum of these paired differences. Every answer is checked against the total the
client expects, for both services, and a run with a wrong answer or an error is not valid. The first
1,000 pairs of each run are sent and checked but not counted. Each run starts a new proxy and a new
lone service.

**2. The time from a replica fault to its rejoin.** One load thread of `tmr_timing` sends ADD requests
to the group back to back over one connection, and keeps the start and end of each. The main thread,
once per fault:

1. waits until the status device (`/dev/tmr/timing/status`) shows `mode=TRIPLEX`, all three slots
   `HEALTHY` and `resync_step=idle`, and the load has had 400 more requests answered since the last
   rejoin; then waits a further pseudo-random 0 to 10 ms, so that the kill does not fall at one fixed
   point of a request;
2. reads the pid and the generation of the next slot (0, 1, 2, 0, ...) from the status device;
3. takes t0 with `clock_gettime(CLOCK_MONOTONIC)` and sends that pid SIGKILL;
4. reads the status device again and again until it shows the slot `HEALTHY` with a higher generation.
   Each read starts once at least 250 µs have passed since the start of the one before; while it
   waits, the thread calls `sched_yield()` rather than sleep. The span between two
   reads is measured (`res`, below), not assumed. t1 is the end of the first read that shows the
   rejoin.

The figure is t1 − t0. In it the proxy finds that the replica died, answers the client from the two
that agree, starts a new generation in that slot, waits for it to connect and answer PING, copies the
state of the two healthy replicas into it, reads the state back, and lets it vote again
(`src/proxy/lifecycle.c`, `src/proxy/worker.c`, `src/proxy/resync.c`, `src/libreplica/tmr_replica.c`).
Figures 1, 2 and 3 are of this project's software as a whole on this VM: they include the operating
system's own work, and are not a measurement of it.

**Polling resolution.** The rejoin happened after the start of the read before the one that showed it,
and before the end of the one that showed it, so t1 is late by at most the span between those two:
`res`. Over the 600 faults at 8 bytes `res` had a median of 0.31 ms, a 99th percentile of 0.44 ms and a
maximum of 0.80 ms; at 16,392 bytes 0.31, 0.49 and 1.17 ms; at 65,536
bytes 0.31, 0.45 and 0.62 ms. Figure 2 is therefore an overestimate by somewhere between 0 and `res`.

**State sizes.** `counter_svc`'s state is its 8-byte total, followed by `-p <bytes>` bytes worked out from
the total. The rows are without `-p` (8 bytes), with `-p 16384` (16,392 bytes: 8 plus 16 KiB) and with
`-p 65528` (65,536 bytes, `TMR_STATE_MAX`, the most the proxy takes).

**3. How long a client is held while a replica is brought back.** While the new replica's state is
copied, the proxy takes no request, and a client that sends then waits. Exactly as measured: for each
fault of figure 2, among the load thread's requests whose interval from send to reply overlaps
[t0, t1] (every request that was in flight at any moment between the kill and the rejoin), the longest
round trip. The figure is the median, 99th percentile and maximum of that over the faults. There is one
client, and it sends back to back, so one of its requests is always in flight.

## How far figure 3 can be trusted

Figure 3 is an absolute round trip, and the longest of the many in a fault window, so the ordinary spread
of round trips on this VM is in it as well as the wait for the copy. To tell the two apart, `tmr_timing` also takes
a control for each fault: the longest round trip of as many load requests as overlapped [t0, t1], taken
just before the kill (all sent after the last rejoin, so with no fault in them). It reports in how many
faults the hold was longer than its control; it does not print the controls.

| State | Hold longer than its control |
|---|---|
| 8 bytes | 487 of 600 faults |
| 16,392 bytes | 587 of 600 faults |
| 65,536 bytes | 600 of 600 faults |

At 8 bytes that is about four faults in five: at that size the wait for the copy is small next to the
ordinary spread of round trips on this VM, and in the other fifth it cannot be told apart from it, so
the figure says as much about the VM as about the resync. At 65,536 bytes the hold stands out in every
fault. 16,392 bytes is in between.

## Checks that a run is valid

`tmr_timing` refuses to measure unless the smallest step by which the clock advanced, over 20,000
reads in a row, is under 1 µs. A run of
figure 1 is valid if every answer of both services was the expected total and no request failed. A run of
figures 2 and 3 is valid if every load request was answered with the expected total, the group completed
exactly one resync per fault and gave up none, no start failed, nothing was refused, no request was left
without a majority, and the proxy voted on every request it received. All 20 runs of the final
transcript were valid; the proxy's own statistics line for each run is in the transcript.

## Does the polling change what it measures?

The status device is a resource manager inside the proxy, so reading it every 250 µs or more is work
for the proxy. The run therefore has one more set of 200 faults at 8 bytes with the reads at least
1,000 µs apart.
Its median rejoin was 13.11 ms against 12.47 ms at 250 µs; its `res` had a median of 1.06 ms against
0.31 ms, so most of the difference is the coarser polling itself, and the three runs at 250 µs had medians
from 12.47 to 12.49 ms. Polling four times as often did not make the rejoin slower.

## What is doubtful

- **Noise.** Figure 1 has a long tail: its spread over the 100,000 pairs was 1st percentile −11.5 µs,
  25th 20.0 µs, 75th 64.1 µs, 90th 96.2 µs, and 3,072 samples (3.1 %) were below zero, which happens
  only when the request to the lone service took longer than the one through the proxy. The ten run
  medians lay between 37.6 and 39.3 µs, so the median is stable; the run 99th percentiles lay between
  163.6 and 179.7 µs and the run maxima between 385.6 and 1,943.1 µs. What makes the tail was not
  investigated.
- **Outliers in figures 2 and 3.** At 8 bytes, two faults of 800 (one of the 600 in the table and one of
  the 200 of the polling check) had a hold over 2 ms: 5.3 and 2.9 ms. That they are the faults
  whose rejoin took 17.8 and 15.2 ms comes from the run's raw samples, one line per fault, which
  are not published; the transcript gives each run's maximum only. In each, the reads of the status device went on at their usual pace while the
  request waited, so our reader and the proxy's status thread were running. **What follows comes from
  development runs, which are not published:** in the development runs with `-c` (which also print the controls, and a trace of the slot's states as the reads saw them),
  outliers of a few milliseconds turned up about as often in the fault-free control windows as in the
  fault windows. Holds over 10 ms were seen four times in about 3,200 faults at 8 bytes over all the
  runs, the longest 63.6 ms with a rejoin of 76.3 ms, in a run that polled every 100 µs; none of the
  about 2,300 control windows that were printed held a round trip as long. In the one of these that was traced, the status device showed the slot `RESTARTING` for
  about twice as long as usual and well after the held request was sent, and then showed the snapshot
  step, normally too short for a read to see, for about 4 ms. The cause was not found: whether the VM
  held the proxy's threads up, or the proxy held the request itself, is not known. One thing not
  checked: the voter thread writes each of the proxy's log lines itself, and a restart and a resync log
  several.
- **One client, one kind of fault.** Every fault is a SIGKILL, found by the proxy as a death. A replica that
  stops answering is found only at the request deadline (100 ms by default) and is not measured here; nor
  are several clients, or faults during a resync.
- **Figure 2 includes the polling** (above) and the time to send the signal and read the status device;
  nothing is subtracted for them.

## Code and how to run it

- `tests/timing/tmr_timing.c`: the measuring program. `run_added()` is figure 1; `run_fault()` with the
  load thread `load_main()` is figures 2 and 3; `read_pic()` reads one picture of the status device. Its
  head comment states each definition.
- `tests/timing/timing_target.sh`: one run on the target. It starts the proxy (and for figure 1 the lone
  service) with default settings, runs `tmr_timing`, stops everything and removes its logs.
- `scripts/run_timing.sh`: from the build host. It deploys, takes the VM's lock, runs all of it, pools the
  samples and writes the transcript `reports/timing-<date>[-<TMR_REPORT_TAG>].txt`, which holds only the
  figures above with their counts and settings. The raw samples (paired differences, one line per fault)
  stay on the build host under `build/timing/`. After a valid run no samples or logs are left on the
  target; after a run that failed, the proxy's log is kept there to be looked at.
- `make timing` builds `build/x86_64/tmr_timing` and runs the script. The program is not part of `make` on
  its own. Settings come from the environment: `TIMING_RUNS`, `TIMING_PAIRS`, `TIMING_WARMUP`,
  `TIMING_FAULT_RUNS`, `TIMING_FAULTS`, `TIMING_PADS`, `TIMING_POLL_US`, `TIMING_SETTLE` and
  `TIMING_POLL_CHECK_US` (the head of the script gives each with its default; the defaults are those of
  the run above).

Everything ran on the VM the project's tests use: QEMU x86_64 with 4 processors and 1 GB of RAM, built
by `scripts/vm-create.sh`. The proxy ran with its default settings (`-d 100 -r resync -R 1000`) and every
program at the priority the shell started it with.
