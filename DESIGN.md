# Trimaran: the design

This is the short account of how `tmr_proxy` works, the decisions behind it,
the faults it is built for and its limits. How to build it, run it and use it
on a service of your own is in the [README](README.md); what it costs in time,
measured on QEMU under WSL, is in [TIMING.md](TIMING.md).

## What it is

`tmr_proxy` runs three replicas of one message-passing service and serves
them under the service's own name. A client opens that name and sends as it
would to the service; it cannot tell that there are three. Each request goes
to all three replicas in the same order, and the client is answered once two
replicas have given the same answer. A replica that crashes, hangs or answers
differently is killed, a new one is started, it is given the state of the two
that kept running, and it votes again. If fewer than two replicas are left to
agree, the proxy refuses to answer (`SAFE_STOP`) rather than guess.

The design's rule: **the proxy delivers no answer that two replicas did not
give identically.** No run of the suite, the campaign or the sweeps in
`reports/` delivered one; the planted defects of the mutation test show what
breaking the rule looks like, and each is caught.

## Processes and threads

- **The proxy** is one process. Its **voter** thread is the only thread that
  changes the group: it takes requests, sequences them, votes, replies, keeps
  every deadline and decides every restart. Without `-k` it never blocks on
  a replica. With `-k` it also writes the record, and waits for that write
  (`fsync()`), and before a take-over or a new group it waits until the old
  replicas are gone.
- **One worker thread per replica** does the blocking send of each request
  to its replica, one request at a time and in sequence order, at the
  client's priority, and tells the voter the outcome with a pulse.
- **A status thread** serves `/dev/tmr/<group>/status` (read-only text) and
  `/dev/tmr/<group>/ctl` (operator commands, root only). A command is handed
  to the voter as a pulse.
- **The replicas** are ordinary processes started by the proxy with
  `posix_spawn()`. A service that is to be restarted with its state links
  `libtmr_replica` and adds one call to its receive loop.

## The request path

1. The voter takes a new request only when it can start one: no request is
   undecided, the open-request window has room, and no state copy or scrub
   is under way. The window (4 entries; 1 with `-k`) holds requests that are
   decided but still wait for a slow replica's answer, so a slow replica
   lets at most three more requests be taken meanwhile. Until then it receives pulses only, and clients
   that send meanwhile wait, unreceived. Nothing is queued inside the proxy.
2. It gives the request the next sequence number and appends it to the queue
   of every replica in the vote, so every replica executes the same requests
   in the same order.
3. Each worker takes its client's priority, sends, stores the outcome and
   sends the voter a pulse that carries the slot, the replica's generation
   and the sequence number.
4. The voter votes and replies once. The reply buffer is zero-filled before
   each send and compared whole, so that the vote does not depend on a
   reply length.

## The vote

Each replica's outcome is a reply (status and bytes), an error, or a failure
(the send failed, or the deadline passed). Two outcomes are equal when they
are the same kind with the same status or error and byte-identical buffers.
A failure equals nothing.

| Situation | What the proxy does |
|---|---|
| Two equal outcomes, not failures | Decides at once and replies; does not wait for the third |
| A later outcome differs, is a failure, or is missing at the deadline | That replica is faulty: one fault masked. It is killed, restarted and resynced |
| The first two differ, the third is open | The third decides; the odd one out is faulty |
| Three replicas and no two equal | No majority: `EIO` to the client, `SAFE_STOP` |
| Two replicas (one is being replaced) | Both must agree; anything else is no majority |

A wrong answer can therefore only reach a client if two replicas give the
same wrong answer, which is outside the fault model.

## Deadlines

Every deadline belongs to the voter, and one timer is armed for the earliest
one. The values are settings, not measurements.

| Deadline | Option, default | When it passes |
|---|---|---|
| Request | `-d`, 100 ms | The replica that has not answered is faulty and is killed; the worker has no time limit of its own and waits until its send ends |
| Start | `-t`, 2000 ms | The new replica is killed and its slot's restart budget shrinks |
| Resync | `-R`, 1000 ms | The state copy is given up, the replica killed, the intake opened again |

The request deadline is counted from the moment the request is sequenced, the
same instant for all three replicas, so it is a **lag bound**: it limits how
far one replica may fall behind the other two. Deadlines and deaths are
handled at a supervisor priority (`-P`, default 50) above the clients'.

**The intake guard.** Intake is closed only while a request is undecided,
while the window is full, or during a state copy or a scrub, and each of these
ends by a deadline. So, give or take the time until a killed replica is collected,
the proxy does not go longer than `d + R` without taking a request. If
`2(d + R)` and one second more pass, something is waited for that no
deadline ends: a defect of the proxy, a machine that stood still for longer
than that second, or, with `-k`, a write of the record that took that long.
The proxy then logs `fatal: no request has been taken for …`, stops its replicas and
ends, rather than leave its clients waiting. An idle
group and a group in `SAFE_STOP` are never ended by it.

## A replica's life, and the resync

A replica is found faulty by a failed send, by the process-death notice the
proxy registers for, by the request deadline, by the vote, or by the state
scrub. It is killed and its slot is started again with the next generation in
its name (`counter.r1.g2`). A slot whose new replicas fail five times in a row
without one right answer (`-n`) is left `FAILED` until an operator acts.

The default, `-r resync`, brings a new replica in with the state of the two
others:

1. **Start**: spawn, wait for the replica's name, and ask it with a `PING`
   whether it can give and take its state. A service that cannot is never
   restarted (the group goes on with two).
2. **Cut**: close the intake.
3. **Drain**: wait until the requests sequenced before the cut are decided.
4. **Copy**: ask both healthy replicas for their state, require the two to be
   byte-identical, install it in the new replica and read it back.
5. **Reopen**: the new replica votes again; clients that sent meanwhile are
   served, each request exactly once.

Clients that send during steps 2 to 5 wait; how long is measured in
TIMING.md. `-r stateless` lets a restarted replica vote at once, for a
service that keeps nothing between requests (the proxy cannot check that
declaration); `-r off` leaves a replica that was taken out out.

**The state scrub** (`-s <n>`, off by default) finds a flipped bit that no
answer has shown yet: every n requests the proxy closes the intake, asks the
three replicas for a 64-bit digest of their state, and votes on the digests.
A replica whose digest differs from two that agree is replaced as above.

## Who a replica answers

Each replica registers a name of its own, which the library does not assume
only its proxy opens, and a message sent there is not voted on. So `libtmr_replica` answers only the
process that started the replica, its proxy: it asks who sent each message
(`MsgInfo()`) and refuses every other sender with `EPERM`; with `-k` it
also lets processes of the proxy's security type read its state (below). On
the image with
the project's security policy (`image/tmr.secpol`) the proxy and its replicas
also have types of their own, and the policy lets only the proxy's type
connect to a replica's channel.

The proxy and its replicas do not run as root: started as root, the proxy
keeps five process-manager abilities, locks them, and takes a user that is
not root for good (`tmr_drop_root()`); see the README, "Not root".

## When the proxy itself is started again: `-k`

Off by default; with it off, nothing in this section exists. With
`-k <record file>` and a launcher configured to start the proxy again when it
ends (the lander's fifth scene configures `slm` for that), a proxy that crashes is
covered:

- The proxy writes a **record** of what the group is: the service it is
  for; whether the group is forming, serving, being taken over, in
  `SAFE_STOP` (and why) or ended; which slots hold the state; each slot's
  latest generation and its process; during a take-over, the old replicas
  and the digest two of them agreed on; and a count of its own starts since
  a request was last decided. `SAFE_STOP` is written there before the first
  request is refused for it. The `FAILED` slots are not in the record: a
  take-over starts all three slots afresh.
- A proxy that is started with that record finds the old replicas **by
  name**, checks each process behind a name against the record, and **does
  not adopt them**: it asks each for a digest and its state, takes the state
  two of them agree on, gives it to three new replicas, reads it back from
  each, writes that the new three are the group, and only then stops the old
  ones. Fewer than two that agree: `SAFE_STOP`.
- A replica gives its state to a process that did not start it only for
  reading (a digest and the state itself, never a new state), and only to a
  sender of the proxy's security type. It does not check that its own proxy
  is gone: any process of that type can read the state, the proxy of
  another group among them. That is a limit (below).
- With `-k` a request is sequenced only when every voting replica has
  answered the one before (a window of 1), so after the proxy's death the
  replicas differ by at most the one request in flight, and two of three
  agree.
- Brakes on a restart loop: a fatal error while the group serves latches
  `SAFE_STOP` first; the proxy counts its starts that decided no request and
  latches `SAFE_STOP` at the restart budget; and the launcher has its own
  limit. Not every exit latches: a fatal error while a group is formed or
  taken over writes nothing for it, an orderly stop writes that the group
  ended, and a worker's pulse or the voter's receive that fails with
  `ENXIO`, `ESRCH` or `EBADF` ends the proxy as a killed one, leaving the
  state to be taken over. A loop that decides a request between its
  restarts is stopped by the launcher's limit alone.

## The fault model

Covered, one fault at a time, with time to repair before the next:

- a replica that **crashes** (its process ends);
- a replica that **hangs** or stops answering within the request deadline;
- a replica that gives a **wrong answer** (a flipped bit in its memory), found
  by the vote at the first answer it changes, or by the scrub;
- with `-k`, a proxy whose **process ends**.

Outside it:

- **two faults at once**: the proxy refuses (`SAFE_STOP`) and delivers no
  wrong answer;
- **two replicas that agree on the same wrong answer** (a common-mode fault:
  the same bug, the same bad input);
- **the machine**: one CPU set, one memory, one operating system, one power
  supply; a fault there is not covered;
- **a proxy that hangs or is alive and wrong**. Nothing checks the proxy; a
  client needs a time limit of its own on every request.

## Decisions

| # | Decision | Rejected alternative, and why |
|---|---|---|
| D2 | Clients reach the service through a `name_attach()` name that the proxy holds; messages are forwarded as raw bytes | Proxying a resource-manager path (`open`/`read`/`devctl`): it needs state per open on three replicas |
| D3 | One worker thread per replica does the blocking send; without `-k` the voter never blocks on a replica | Sequential sends from one thread: one slow replica would hold up the others |
| D4 | A hung replica is found by the voter's own deadline and killed with `SIGKILL` | A time limit on each worker's send: the voter's one deadline is the same instant for all three replicas and bounds how far one falls behind |
| D5 | Vote on (outcome, status, whole zero-filled reply buffer); reply as soon as two agree | An envelope that carries the reply's length: it would force a library into every service |
| D6 | Requests are taken lazily: while one is undecided the voter receives pulses only | Taking every request at once into a queue in the proxy: the proxy would have to track every queued client |
| D7 | A state copy is quiesced: close the intake, drain, copy, verify, reopen | Live catch-up with a replay buffer while requests go on: the quiesced copy is simpler to show correct, and its cost is a pause, which TIMING.md measures |
| D8 | A replica's crash is learned from a registered process-death pulse, which comes to the voter's own channel with everything else it acts on; the voter then asks `waitpid()` which replica it was | A thread that waits in `waitpid()` and tells the voter |
| D9 | A resource manager for status and control only, not on the data path | The whole proxy on the resource-manager layer |
| D10 | Never deliver an answer two replicas have not agreed on; refuse instead | Going on with one replica after a double fault |
| D11 | Plain GNU Make and `qcc`; a pure-C core with no QNX header, built and tested on the host too | QNX recursive makefiles; CMake |
| D12 | A replica that was taken out comes back with the state of the two others (`-r resync`, the default), and only if the service has shown by a `PING` that it can give and take its state | Letting every restarted replica vote once it is connected: two fresh replicas of a service with state can agree on a wrong answer |
| D13 | A replica answers only the proxy that started it (`libtmr_replica`) | Leaving the replicas' names open: a `SET_STATE` sent to each of the three names would change all three states alike, past the vote |
| T1 | The take-back is an option, `-k`, off by default | On by default |
| T6 | The take-back checks the state by the scrub's vote on digests over every replica left | Taking the state of the replica that is furthest ahead |
| T7 | With `-k`, a window of 1 open request | The window of 4: three replicas could then hold three different states with no fault in any of them |
| T8 | `SAFE_STOP`, and why, is kept in the record (the `FAILED` slots are not) | Keeping it in the replicas: in `SAFE_STOP` there may be none left |
| T9 | A restarted proxy where a group had been serving never forms a new group by itself; if it cannot take two replicas back it is in `SAFE_STOP` until `reset` | Starting three fresh replicas: the service's state would be lost and nobody told |

## Limits

The full list is in the README, "What this does not do". The ones that shape
how the proxy can be used:

- Replicas must be **deterministic**: identical requests, identical bytes,
  padding included; no clocks, nothing that differs between replicas.
- A service must be a **pure state machine**: anything it does to the
  outside world would happen three times.
- **One client, as the replicas see it**: a service that depends on its
  client's pid, credentials or connection is not supported.
- **Messages only**: `open`/`read`/`write` are not proxied, and pulses from
  clients are not forwarded.
- **A state of at most 64 KiB**, copied in one message.
- **A pause during a state copy**: clients that send meanwhile wait.
- **`EIO` means "no answer", not "not done"**.
- **The proxy is a single point of failure** without `-k`; with it, a proxy
  that hangs or is wrong is still not covered.
- **With `-k`, any process of the proxy's security type can read a
  replica's state**, also while the replica's own proxy is alive; it cannot
  change it.
- **A service name of at most 96 characters**: each replica's name is the
  service's with up to 15 more; a longer name is refused at start.
- **Deadlines are configuration**: set too low, they make a healthy replica
  look faulty.

## About this repository

The project was built in a working repository that is not published. This
repository is its public cut: the code, the tests, the demos, the scripts and
the final transcripts. Not in it:

- **PLAN.md**, our private log: the working plan and the record of every
  decision. Comments in the code and the tests cite its sections ("PLAN.md
  6.13", "decision 44"); this document and the README hold what a reader needs
  of them.
- **The independent reviews** of the code, which comments cite as "the
  review" and "the review's addendum", and the viewer's design briefs.
  Comments, test texts and the mutation list also name commits and branches
  of the working repository (`main`, `recover`) by their names and hashes.
- **The viewer's other screenshots.** `viewer/screenshots/` here holds only the
  two the README shows; the working repository's others were made from records
  that `reports/` does not keep.
- The transcripts' commits. Every transcript in `reports/` names the commit of
  the working repository it was made at. **The code here is that of `308c97e`**:
  `make evidence`, with the whole suite S1 to S41 (42 scripts, 4,437 checks,
  none failed; `reports/evidence-20261206-308c97e.txt` and
  `reports/target-tests-20261206-308c97e-evidence.txt`), and the mutation test
  (all 64 defects caught, `reports/mutation-tests-20261206-308c97e.txt`) were
  made at it, and this repository was cut from a later commit that changes no
  code: it adds those transcripts, this note and the README's two screenshots
  taken again from the records in `reports/`. Between `f92c0e2` and `308c97e` only
  documents, printed labels and the viewer's title changed, and no C file.
  Earlier runs: the suite with the evidence, the mutation test and the lander's
  demo at `7d75675`; the whole suite again, with S36 to S41, at `f92c0e2` (42
  scripts, 4,436 checks); the campaign, the
  sweeps, M1, the soak, the timing and the pump's demo at `f0dac82`; the viewer
  test, as a replay and live, at `6cba516`. Between `f0dac82` and `7d75675` only
  comments, documents, the tests' printed labels and two lines the lander's
  fifth scene writes to its record changed: every C file is the same once its
  comments are stripped. After `7d75675` the working repository changed the
  viewer's page, the viewer test, documents and transcripts, and added the
  regression tests from Saboteur: S36 to S41, checks in S9, S19, S24 and S34,
  and two test clients (`tests/clients/edge_client.c`, `ctl_client.c`). The
  proxy, its library and the demos' programs did not change. Until `6cba516` the page drew nothing in
  live mode (`make view`, `make view-pump`): opened before the stream's first
  line, as it is while the demo starts, it threw on its first frame and stopped
  drawing. The viewer test then checked replays only; it now checks live mode
  too, with the page opened before the first line. The viewer test at
  `f0dac82` had failed once: for the lander's first scene the browser that
  replays the record returned a page with nothing in it, so that scene's
  checks did not run; the cause was not found, and the runs after it passed in
  full.
