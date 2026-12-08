# Trimaran

Trimaran is a triple-redundancy replication proxy for QNX 8.0, and an entry for
the QNX Global Hackathon; work on it began on 24 November 2026. It runs three
replicas of a message-passing service, sends every client request to all three,
and answers the client only with a reply that two replicas gave identically. A
replica that crashes, hangs or answers wrongly is taken out, started again and
given the state of the other two, while the service goes on answering. It is
built with `qcc` and tested on QNX 8.0.0 x86_64 in QEMU.

<img src="viewer/screenshots/lander-scene2-last.png" width="49%" alt="Lander demo, scene 2: after one flipped bit the restart-only lander crashes at 44.9 m/s and the protected lander lands softly at 0.8 m/s"> <img src="viewer/screenshots/pump-scene2-last.png" width="49%" alt="Pump simulation, scene 2: after one flipped bit the restart-only pump runs three times too fast and the protected pump delivers as prescribed">

**Video (2:55):** https://youtu.be/9MpW49ApIkQ

**Three results**, on QNX 8.0 under QEMU, seeds 1 to 200. "Restart-only" is one
copy of the service, started again by a restarter of this project if it dies.

- **One flipped bit in the lander's guidance**, one of eight bits chosen because
  a flip there changes the next answer: restart-only crashed in 107 of 200
  runs; with Trimaran all 200 landed softly, with no wrong answer.
- **One flipped bit in the pump's dose service**, any of its 192 bits:
  restart-only over-infused in 42 of 200 runs; with Trimaran all 200 were
  delivered as prescribed.
- **A campaign of 419 random faults over 200 lander runs:** no wrong answer
  reached the protected lander; restart-only was given 32,995 and the
  unprotected lander 12,897.

**No QNX SDP?** Run `make host-test` and `make view-replay` (Python 3 and a
browser): the unit tests, and the demos' recorded runs in the viewer.

**Contents:** [fault model](#the-fault-model-what-three-replicas-on-one-machine-cover) ·
[quick start](#quick-start-from-clone-to-both-demos-and-the-viewer) ·
[QNX mechanisms](#qnx-mechanisms-and-where-each-is-used) · [the demo](#the-demo) ·
[the campaign](#the-campaign) · [the pump](#the-second-demo-an-infusion-pump-simulation) ·
[your own service](#running-the-proxy-on-your-own-service) ·
[limits](#what-this-does-not-do) · [AI use](#ai-assisted-development) ·
[licence](#licence) · design in [DESIGN.md](DESIGN.md) · times in [TIMING.md](TIMING.md)

## The fault model: what three replicas on one machine cover

The proxy runs three replicas of one program on one QNX system. That covers a
fault that strikes **one replica**, and makes it differ from the other two:

- a replica that **crashes** (its process ends): the proxy takes a failed send,
  or the process-death notice it registers for, as the replica's crash;
- a replica that **hangs** or stops answering: found by the request deadline;
  the proxy kills it;
- a replica that **answers wrongly**, or whose **state has been corrupted** (a
  flipped bit in its memory): found when its answer differs from the two
  others', when its state is compared with theirs while a new replica is
  brought up to date, or, with the state scrub switched on (`-s`), when the
  three states are compared every so many requests.

The client gets the answer the two others agree on and does not see the
fault. The faulty replica is replaced while the two others go on serving.

It does **not** cover:

- **A bug common to all three.** The three replicas run the same code on the
  same requests, so a fault in that code, or in the requests themselves,
  gives the same wrong answer three times, and the vote agrees with it. The
  same holds for a wrong specification, wrong sensor data sent by the client,
  or a service whose state was wrong before it was copied. Three replicas of
  one program defend against faults that differ between replicas, not against
  faults they share. Different implementations of the same service ("N-version"
  design) would be needed for that, and are not attempted.
- **The machine.** One CPU set, one memory, one operating system, one power
  supply. A fault there is outside what three replicas on one machine cover.
- **The proxy itself.** Without `-k`, it is a single point of failure: if it
  is killed, the service is gone, and its replicas keep running without it. A client has to
  have a fallback of its own; both demo clients do (the lander flies by its
  backup law to a hard landing, the pump stops with its alarm), and test S29
  kills the proxy under each. **A client must have a time limit of its own**
  on every request, and not rely on an error alone to tell it that the proxy
  is gone. Both demo clients have one, and S29 also kills the proxy while a
  replica is frozen, under each of them. An option that is off by default,
  `-k`, lets a launcher start a proxy that has crashed again and lets the new
  proxy take the state back from the replicas
  ([below](#a-proxy-that-is-started-again--k)). A proxy that hangs, or one
  that is alive and wrong, is not covered by it either.
- **Two faults that overlap.** If a second replica fails before the first has
  been replaced, two replicas no longer agree on anything and the proxy refuses
  every request with `EIO` (`SAFE_STOP`). It does not guess. This includes a
  fault of a healthy replica while a new one is being given its state.
- **Faults that do not change an answer or the state that is compared**, until
  they do. A flipped bit is found at the next answer it changes, at the next
  state copy, or at the next scrub if the scrub is switched on. A fault in
  memory that is not part of the state the service gives (`get_state`) and
  never shows in an answer is not found at all.
- **Time.** The proxy promises no response time. What it adds to a request,
  and how long a repair takes, were measured on a QEMU VM and are in
  [TIMING.md](TIMING.md), with how they were measured; they are not figures
  for real hardware.

## Quick start: from clone to both demos and the viewer

You need an x86_64 PC with Ubuntu 24.04 (native, or in WSL2 on Windows 11)
with KVM, and a free non-commercial QNX licence.

1. Get QNX SDP 8.0. Create a myQNX account, obtain the free non-commercial
   licence ("QNX Everywhere", <https://qnx.software/en/developers/get-started/qnx-everywhere>),
   install the QNX Software Center for Linux, and install "QNX Software
   Development Platform 8.0" with the x86_64 target into `~/qnx800`.
2. Host packages and KVM:
   ```bash
   sudo apt update && sudo apt install -y build-essential git qemu-system-x86 qemu-utils bridge-utils net-tools openssh-client sshpass
   sudo usermod -aG kvm "$USER"     # then log in again (under WSL: wsl --shutdown)
   ```
3. Clone, and set up the VM's network once (needs root once; it installs
   libvirt's bridge and lets QEMU use it):
   ```bash
   git clone https://github.com/Anshul-bajaj17/trimaran.git
   cd trimaran
   sudo scripts/host-net-setup.sh ~/qnx800
   ```
4. Build the programs and the QNX 8.0 image, and boot it. `vm-run.sh` stays
   in the foreground with the QNX console; leave it running and use a second
   terminal.
   ```bash
   make image        # cross-builds everything with qcc into build/x86_64/, then builds the VM's image with the programs in it
   ./scripts/vm-run.sh
   ```
   At the end of every boot the image checks itself: it starts the proxy
   with three replicas, kills one under load, and prints the verdict on the
   console (`tmr boot check: PASS ...`; [image/boot_check.sh](image/boot_check.sh)).
   The image also loads a security policy at every boot
   ("With a security policy" below).
   If `vm-run.sh` refuses to start under WSL, it says why and prints the
   repair command (`scripts/host-repair.sh`, run as root). The first
   `make image` makes an SSH key, `~/.ssh/id_ed25519`, if there is none: the
   image trusts it for root, and the scripts reach the VM with it.
   `make image` refuses while the VM runs, since it writes the VM's disk;
   stop the VM first (Ctrl-A then X in its terminal).
5. In the second terminal, the unit tests on the build host:
   ```bash
   make host-test
   ```
6. Make the second terminal **100 columns by 34 rows**, and run the two demos:
   ```bash
   make demo         # the lander: five scenes
   make demo-pump    # the infusion pump simulation: five scenes
   ```
   Each copies the programs to the VM and runs its scenes, described below,
   in this terminal. For a recording at 1080p, choose the font size at which
   100 by 34 fills the screen. A larger window works too: the picture is its
   top 34 rows and first 100 columns, each scene begins by clearing the whole
   terminal, and the rows below the picture are kept empty.
7. The same demos as a picture, in a browser:
   ```bash
   make view-replay DEMO=lander     # the lander's saved run; then open http://127.0.0.1:8642/
   make view-replay DEMO=pump       # the pump's
   ```
   It needs Python 3 and a browser on the build host, and not the VM: it
   replays the newest stream of that demo saved in [reports/](reports/), and
   says which file that is; without `DEMO` it replays the newest of either. `STREAM=<file>` names another. `make view` and
   `make view-pump` run a demo on the VM and show it live in the same page.
   Ctrl-C ends the server.

One run at a time on the VM. Every demo, sweep, campaign and test run, and
`make deploy`, takes a lock on the VM first; a second one started beside it
refuses with "the VM is in use by ..." and touches nothing. Without that two
runs stop each other's scenes, since both stop the demo's programs by name
(`make lock-test`).

More, each on the VM: `make target-test` runs the scenario tests S1 to S41,
`make soak` 250,000 requests with no fault injected, `make campaign` the
fault campaign described below, `make timing` the timing of [TIMING.md](TIMING.md),
`make mutation-test` plants sixty-four deliberate defects and requires the
test aimed at each to fail
([tests/mutations/README.md](tests/mutations/README.md)), and `make evidence`
writes one transcript of the build, the target, a group seen with `pidin`,
the status file and `slog2info`, and the whole suite. `make image` is
`scripts/vm-create.sh` plus the programs, the boot check and the security
policy; `scripts/image.sh --no-policy` leaves the policy out and
`scripts/image.sh --plain` builds the image without any of them. Transcripts of the
last runs are in [reports/](reports/). In a transcript that passes, a line
`FAIL` printed by `counter_client` is the client's own verdict on a run in
which the test expects errors; the test's checks, marked `ok:` and `FAIL:`,
and the result at the end are what count. One check of S11 failed once, in one run
of the suite, and has not been explained.

S36 to S41 and the checks added to S9, S19, S24 and S34 are regression tests from Saboteur, for the gaps it found: AT001, AT005, AT006, AT024, AT028, AT030, AT040, AT051, AT052, AT059, AT068 and AT074.

## QNX mechanisms, and where each is used

Every row names the file and function that uses the mechanism, and a test
of the proxy's behaviour that depends on it. The tests are `tests/target/s<nn>_*.sh`
(run by `make target-test`) and M1 is `make m1`. `make evidence` shows most
of these rows at work in one transcript.

| QNX mechanism | Used for | File and function | Test |
|---|---|---|---|
| Synchronous message passing: `MsgSend()`, `MsgReceive()`, `MsgReply()`, `MsgError()` | Each request goes to three replicas, and the client gets the one voted answer or an error | `src/proxy/worker.c` `worker_main()` (the sends); `src/proxy/voter.c` `voter_run()`, `on_request()`, `apply_result()` | M1, S1, S4 |
| Names: `name_attach()` on a channel of the proxy's own (`ChannelCreate()`, `dispatch_create_channel()`), `name_open()` | The proxy takes the service's name once three replicas are healthy; each replica has a name of its own for every generation | `src/proxy/main.c` `main()` (the channel), `tmr_dispatch()`, `tmr_serve()`; `src/proxy/worker.c` `start_replica()` | M1, S2, S13 (the name is absent while the group forms) |
| Who is behind a connection: `ConnectServerInfo()` | A worker accepts a replica's name only if the process behind it is the one it spawned; and it tells a dead connection from an error answer | `src/proxy/worker.c` `start_replica()`, `connection_dead()` | S11 (a name that is taken) |
| Pulse-only receive: `MsgReceivePulse()` | While a request is undecided, and during a state copy or a scrub, clients wait, unreceived, and nothing is queued in the proxy | `src/proxy/voter.c` `voter_run()` | S15 and S23 (clients' requests not yet taken), S12 |
| A message in parts, and read from the sender: `MsgSendv()`, `MsgRead()` | A state of up to 64 KiB travels behind a fixed header, into a service whose own receive buffer stays small | `src/proxy/worker.c` `worker_main()`; `src/libreplica/tmr_replica.c` `tmr_replica_filter()` | S17, S12 (the 65,536-byte state) |
| The sender of a message: `MsgInfo()`, `struct _msg_info` | A replica answers only the process that started it, so nothing reaches a replica past the vote; the proxy sizes the reply from the client's own buffer | `src/libreplica/tmr_replica.c` `from_whom()`; `src/proxy/voter.c` `on_request()` | S19 |
| The sender's security type, in the same structure (`type_id`) | With `-k`: a replica gives its state, to read only, to a process of the proxy's security type, and to no process without it | `src/libreplica/tmr_replica.c` `from_whom()` | S32 part 2 |
| A name as a lock: `name_attach()` of `tmr-proxy.<service>` | With `-k`: one proxy for a service at a time; a proxy that cannot attach the name ends | `src/proxy/keep.c` `keep_begin()` | S31 part 6 |
| A file opened before root is given up; `pwrite()`, `fsync()` | With `-k`: the record of the group, which a replica of the proxy's own user cannot open | `src/proxy/keep.c` `keep_open()`, `put()` | S32 parts 1 and 3 |
| A time limit on one send: `TimerTimeout()` | With `-k`: a survivor that does not answer the new proxy's question does not hold it | `src/proxy/keep.c` `ask()` | S30 part 3 |
| Pulses: `MsgSendPulse()`, and the pulse codes `_PULSE_CODE_DISCONNECT`, `_PULSE_CODE_UNBLOCK` | Workers report results to the voter; the operator's commands reach it; a client that leaves or gives up is handled | `src/proxy/worker.c` `pulse_voter()`; `src/proxy/statusdev.c` `io_write()`; `src/proxy/voter.c` `on_pulse()` | S1, S9, S24 |
| A timer that delivers a pulse: `timer_create()` on `CLOCK_MONOTONIC`, `SIGEV_PULSE_INIT` | The request, start and resync deadlines, at a priority above the clients | `src/proxy/deadline.c` `deadline_init()`, `deadline_arm()` | S3 (request), S11 (start), S6 and S14 (resync) |
| A registered system event: `MsgRegisterEvent()`, `procmgr_event_notify(PROCMGR_EVENT_PROCESS_DEATH)`, `SIGEV_MAKE_UPDATEABLE` | The proxy asks to be told of a replica's death, so that it learns of it also when nothing is in flight and while the replica starts | `src/proxy/lifecycle.c` `lifecycle_watch_deaths()` | S2 (the idle kill), S11 |
| Client priority: `pthread_setschedprio()` before the send | Each worker sends a request to its replica at the priority of the client that sent it | `src/proxy/worker.c` `worker_main()` | S8, S10 |
| Priority-inheritance mutexes: `pthread_mutexattr_setprotocol(PTHREAD_PRIO_INHERIT)` | The job queues and the published status are shared by threads at different client priorities and a low-priority reader | `src/proxy/main.c` `main()`; used in `src/proxy/worker.c` and `src/proxy/statusdev.c` | Exercised by S10 and S13; no test of its own |
| A resource manager: `resmgr_attach()`, the `iofunc` layer with an extended OCB, a read and a write handler (`iofunc_read_verify()`, `iofunc_write_verify()`, `resmgr_msgget()`) | `/dev/tmr/<group>/status`, read-only text for `cat` and scripts, and `/dev/tmr/<group>/ctl`, write-only, for the operator's commands | `src/proxy/statusdev.c` `status_start()`, `io_open()`, `io_read()`, `io_write()` | S13, S24, S2 (the file against the test's own counts) |
| Process creation with attributes: `posix_spawnp()`, `posix_spawnattr_setschedparam()`; `waitpid()` | Replicas are started, and started again, at a low base priority, and collected when they end | `src/proxy/worker.c` `start_replica()`; `src/proxy/lifecycle.c` `reap()` | S2, S11 |
| The system logger: `slog2_register()`, `slog2f()` | Every fault, restart, resync and operator's command is an event, read with `slog2info -b tmr_proxy` | `src/proxy/log.c` `log_init()`, `emit()` | S2 and S23 (read it back), S14 (numbered mismatches) |
| Process-manager abilities: `procmgr_ability()` with deny, lock and inherit, then `setgroups()`, `setgid()`, `setuid()` | The proxy, its replicas and the services give up root at their start and keep only the abilities they need: five for the proxy, one for a service | `src/common/privilege.c` `tmr_drop_root()`; called in `src/proxy/main.c` `main()` and in each service's `main()` | S27 |
| Security policy: `secpolcompile`, `secpolpush`, `secpol_transition_type()`, `default_spawn_type`, channel `connect` rules, `allow_attach` | Types for the proxy and its replicas; our policy gives only the proxy's type a rule to connect to a replica. S28 sees a replica refuse a process that is not root, the services' own user and the replicas' own type, also for a service without the library; root without a type is not refused | `image/tmr.secpol`; `src/common/privilege.c` `take_type()`; `scripts/image.sh` | S28; the boot check |
| `slm`, the System Launch and Monitor | The lander's fifth scene starts the proxy under `slm`, with `-k` and its security type (`<SLM:type>`); the demo's configuration tells `slm` to start it again when it ends | `demo/lander/slm_proxy.sh` | S22 scene 5 |
| Image customisation: `mkqnximage` with files in `local/snippets` | A QEMU image that holds the programs and checks itself at every boot | `scripts/image.sh`, `image/post_start.custom`, `image/boot_check.sh` | `make image`, then the verdict on the console; `make evidence` prints the last one |
| The process file system: `/proc/<pid>/exefile`, thread states through `pidin` | Used by the tests only: which processes run, and which thread is blocked on which process | `tests/target/lib.sh` `svc_look()`, `send_blocked()`, `reply_blocked()`; S2M and S20 call `pidin` themselves | S14, S15, S23, S27, S31, S32 (the helpers); S2M, S20 |

The proxy is built with `qcc -Vgcc_ntox86_64 -std=c11 -D_QNX_SOURCE -Wall
-Wextra -Werror -Wconversion` ([Makefile](Makefile)); its voting and lifecycle
cores (`src/core/`) include no QNX header and are also built and tested on
the host.

## The demo

Two landers descend side by side, each asking a guidance service for a
throttle command once per tick. Both run the same client program
(`lander_sim`), with the same seed and the same faults:

- left, **restart-only**: one service, restarted if it dies. One
  `guidance_svc`, run by a small restarter of this project
  (`demo/restarter.c`), which starts it again whenever its process ends.
  No vote, no state copy;
- right, **protected**: `tmr_proxy` in front of three `guidance_svc`
  replicas.

A third configuration, **unprotected** (one `guidance_svc` that nobody
restarts), is not on the screen; the tests, the sweep below and the campaign
fly it too.

The guidance keeps state from one tick to the next (a filtered altitude and
an integral term), so a restarted replica must be given that state before its
answers are right again. Each lander also runs its own fault-free instance of
the guidance law as an oracle: every answer it gets is compared with it, and
a difference is counted as a wrong answer delivered. The oracle only
measures; the lander flies by what guidance answered.

On a tick on which guidance gives no answer at all (an error, a refusal, or
none within the lander's watchdog), the lander flies by a simple built-in
**backup law**. It lands harder on that law, but it lands. It goes on asking
every tick, opens the service's name again if the process behind it has
gone, and **returns to guidance on the first tick that is answered again**.
That is the same for every lander, and it gives restart-only its best
chance: a service that comes back is used at once.

**How a landing is named.** A touchdown at up to 2 m/s is a **soft
landing**. Faster than that and at up to 5 m/s it is a **hard landing**,
which the lander survives. Faster than 5 m/s it is a **crash**. The two
limits are defined in one place in the code, `demo/lander/lander.h`; the
simulator names each touchdown, and the screen, the tests and the reports
take the word from it. Guidance lands at about 0.8 m/s and the backup law at
about 2.9 m/s, so a landing on the backup law is a hard landing. On the
screen the outcome stands under each lander, SOFT LANDING in green, HARD
LANDING in yellow or CRASHED in red, with the speed, and under it one plain
line that says what went wrong with that lander's guidance.

**What the demo does not show: a pause.** The plant advances only when a
tick has its answer (or its error, or the watchdog has run out). While the
client waits, the simulated time stands still. A request that waits behind
the proxy while a state is copied into a new replica is answered late, and
the lander loses no altitude for it, so that pause does not show in the
trajectory or in its hash. A real control loop runs against a clock and
would see the pause as a late command. The same holds on the left for the
time the restarter takes to start the service again. How long clients are
held during a resync is measured in [TIMING.md](TIMING.md).

`make demo` runs five scenes, one caption line each. On the right of every
scene the screen shows the PROXY with one word, above the group: RUNNING
while it serves.

1. **No faults.** Both land softly on guidance, along the same trajectory.
2. **One flipped bit** in the guidance state. The service stays up, so the
   restarter has nothing to restart, and the screen shows the service RUNNING: the service
   on the left goes on answering from a wrong state, and every answer from
   then on is wrong. With the seed of this scene the guidance cuts the thrust and
   the lander on the left crashes. The caption says how often a run of this
   kind ends in a crash (below). On the right the vote finds the replica at
   the same tick; it is replaced, its new state is checked against both
   healthy replicas (size and digest of each), and the lander flies exactly
   the trajectory its seed gives without any fault.
3. **A crash, and later a hang.** The restarter starts the crashed service
   again at once and the lander returns to guidance, but the restarted service
   has a new state, and its answers differ from the oracle's. The hang the
   restarter does not see: a process that hangs has not ended. The lander lands hard, on the
   backup law. On the right both faults are masked, the crash by the
   proxy's crash detection (a failed send or the death notice) and the hang
   by the request deadline, and nothing shows.
4. **Two faults that overlap:** a flipped bit, and three ticks later, while
   that replica is still being replaced, a hang in a second one. The proxy
   refuses to answer, the group shows `SAFE_STOP`, and the protected lander
   lands hard on its backup law, with no wrong answer. The lander on the
   left lands hard too, after wrong answers.

The fifth scene needs the image with the security policy, as `-k` does. On
an image without it `make demo` runs the first four and says that it left
the fifth out:

5. **The supervised process is killed on both sides** at one moment: the
   single service on the left, the proxy on the right. The restarter starts
   the service again; the proxy runs under `slm`, which the demo's
   configuration tells to start it again. The service comes back without its
   state, and its answers differ from the oracle's from then on. The proxy,
   which runs with `-k` ([below](#a-proxy-that-is-started-again--k)), comes
   back, asks the three replicas the dead proxy left for their state, gives it
   to three new ones and stops the old ones; the lander flies by its backup
   law meanwhile and returns to a guidance that still has its state, with no
   wrong answer. The PROXY's word goes from RUNNING to KILLED, TAKING BACK and
   RESTARTED.

   In this scene, and only in this one, both clients run with `-K`: each
   opens the service's name again when the process behind it has died, and
   each is judged by an oracle of its own, which follows the requests the
   service was given. The reason is the one request that was on its way when
   the proxy was killed: it got no answer, and the client cannot know whether
   the service applied it. The oracle of scenes 1 to 4 has one state and
   would call a right answer wrong from then on. The oracle of `-K` keeps
   both possibilities for that request until the next answer shows which one
   holds; an answer that fits neither is a wrong answer. Scenes 1 to 4, the
   sweep and the campaign are flown without `-K` and judged as before.

The screen shows, for each lander: faults injected, faults masked, restarts
completed (a replica that is back in the vote, or a start of the single
service by the restarter after the first), resyncs completed, requests refused
(ticks without an answer), wrong answers delivered. A restart that is begun
and given up, as in scene 4, is in the list of what the proxy did and not in
the count.

The demo is slowed down so that it can be watched: the landers are paced,
and a replica that the proxy restarts waits a moment before it registers its
name, so that its restart can be seen and so that in scene 4 the second
fault comes while the first replica is still being replaced. Both are
settings of the demo (`demo/lander/demo_run.sh`, `guidance_svc -L`), not of
the proxy. The service that the restarter starts again does not wait.

**The restarter.** The restart-only side is run by `restarter`
(`demo/restarter.c`), a program of this project. It starts the service with
the arguments it was given and, whenever the service's process ends, for
whatever reason, starts it again at once with the same arguments: a new
process, with a new state. It writes every start and every end to the log.
It does not look for a hang or for a wrong answer; that is what
"restart-only" means here. The pump's restart-only side uses the same
program (`demo/pump/single_dose.sh`).

**`slm` in the fifth scene.** Only the fifth scene uses `slm`. The demo's
configuration (`demo/lander/slm_proxy.sh`) names the proxy as the one
component, with its security type (`<SLM:type>`) and
`<SLM:repair>restart</SLM:repair>` for when it ends. The demo runs an `slm`
instance of its own for it, with its own configuration file and access point,
and sets the limit on starts (`-R`) far above anything a run does.

**The seeds.** The faults of a scene are drawn from a seed (`faultctl`): the
tick, the replica and the bit. The caption bar shows the seed of each scene.
Every fault a service takes is printed with the seed
(`guidance_svc: <name> fault seed=8 tick=64 kind=flip bit=117`), and
`make demo` keeps the record of the run in `reports/demo-<date>.txt`.
`DEMO_SEED=<n> make demo` flies every scene with seed n.

Scenes 1, 3 and 4 fly seed 1, the first seed there is, not a chosen one.

**Scene 2 flies seed 8, and that seed is chosen.** With seed 1 the flipped
bit is the mildest of the eight: the lander on the left takes 449 wrong
answers and still lands softly, and the point of the scene, that a restarter
does nothing about a wrong answer, shows in one counter. Seed 8 is the first
seed in which that one flipped bit crashes a lander that has nothing to
check its guidance, before a descent without faults would have ended. Seeds
2, 6 and 7 crash such a lander too, in another way: their flip makes the
guidance order full thrust, the lander climbs for kilometres until its fuel
is gone, and it comes down after about 2,400 ticks, nearly five times the
length of a descent. That is a crash like any other in the counts below, and too
long for a scene.

Because the seed is chosen, the screen says how often a run like it ends in
a crash: **"Restart-only crashed in 107 of 200 runs."** Such a run is
one flipped bit as scene 2 draws it and nothing else, for each of seeds 1 to
200. The caption takes the count from the host model when the demo starts
(`faultctl -n 1 200`). The same 200 runs on the target, in all three
configurations (`TMR_TEST_ENV="SWEEP_SCENES=2" scripts/run_sweep.sh 200`,
[reports/scene-sweep-20261128-f0dac82-oneflip.txt](reports/scene-sweep-20261128-f0dac82-oneflip.txt)):

| Configuration | Runs | Soft landings | Hard landings | Crashes | Runs with wrong answers | Restarts |
|---|---|---|---|---|---|---|
| protected (tmr_proxy) | 200 | 200 | 0 | 0 | 0 | 200 |
| restart-only (one service, restarted if it dies) | 200 | 90 | 3 | 107 | 200 | 0 |
| unprotected | 200 | 90 | 3 | 107 | 200 | 0 |

Restart-only and unprotected are the same in every run: the service stayed up, so
nothing was restarted. They took wrong answers in all 200 runs. The
upper four of the eight bits crashed the lander every time; with the lower
four it mostly came down softly all the same (90 soft landings, 3 hard
landings, 6 crashes), after hundreds of wrong answers. The protected lander
landed softly in all 200 runs with no wrong answer: the vote found the
flipped bit and the replica was replaced, every time. The counts are the
ones the model gives.

**How the demo's flipped bit is chosen.** The seed picks one of eight bits,
bits 16 to 23 of the guidance's integral term. That range is chosen, and
chosen for effect: a flip there changes the very next answer, so every scene
with a flip shows one. A flip of a bit picked from all 128 of the state
would often change nothing at all. Worked out in the host model for the same
200 seeds, one such flip alone gives 184 soft landings, no hard landing and
16 crashes, and changes an answer in 88 of the 200 runs. The campaign
(below) flips bits like that on the target, among other faults, and counts
the flips that change nothing too.

Scenes 2 to 4 over seeds 1 to 20, every scene with the same seed, as they
came ([reports/scene-sweep-20261128-f0dac82.txt](reports/scene-sweep-20261128-f0dac82.txt), `make sweep`; the same seed gives every configuration
the same faults):

| Scene | Configuration | Runs | Soft landings | Hard landings | Crashes | Landings on the backup law | Runs with wrong answers | Wrong answers | Ticks without an answer | Restarts |
|---|---|---|---|---|---|---|---|---|---|---|
| 2 | protected (tmr_proxy) | 20 | 20 | 0 | 0 | 0 | 0 | 0 | 0 | 20 |
| 2 | restart-only (one service, restarted if it dies) | 20 | 7 | 0 | 13 | 0 | 20 | 19039 | 0 | 0 |
| 2 | unprotected | 20 | 7 | 0 | 13 | 0 | 20 | 19039 | 0 | 0 |
| 3 | protected (tmr_proxy) | 20 | 20 | 0 | 0 | 0 | 0 | 0 | 0 | 40 |
| 3 | restart-only (one service, restarted if it dies) | 20 | 0 | 20 | 0 | 20 | 20 | 2053 | 1808 | 20 |
| 3 | unprotected | 20 | 0 | 20 | 0 | 20 | 0 | 0 | 3159 | 0 |
| 4 | protected (tmr_proxy) | 20 | 0 | 20 | 0 | 20 | 0 | 0 | 4275 | 0 |
| 4 | restart-only (one service, restarted if it dies) | 20 | 0 | 20 | 0 | 20 | 20 | 60 | 4284 | 0 |
| 4 | unprotected | 20 | 0 | 20 | 0 | 20 | 20 | 60 | 4284 | 0 |

Read with the scenes in mind:

- Scene 2 is where a restarter cannot help: restart-only and unprotected
  are the same row, because the service stayed up. Thirteen of the twenty crash; the
  seven that land, land softly, and had one of the four milder bits. A
  "wrong answer" is an answer that differs from the oracle's; some of the
  19,039 differ by little.
- In scene 3 restart-only gets guidance back after the crash, which the
  unprotected lander does not (1,808 ticks without an answer against 3,159),
  and pays for it with 2,053 answers from a service that has lost its state.
  Both finish on the backup law after the hang, and all forty land hard.
  Which of the two is better off is not something these counts settle. The
  two counts of the restart-only row can move by a few from one run to the
  next: how many ticks pass before the restarted service answers again is
  not the same twice.
- In scene 4 every lander comes down hard, on the backup law. The protected
  lander's gain there is that it was never given a wrong answer, not that it
  landed better.

Test S22 flies the first four scenes in all three configurations without the
screen, each with the demo's seed for it, and checks the mechanisms above;
it flies the fifth by the demo's own script.
How the two comparison landers come down is printed there and not required,
except in scene 2, where the crash is what the scene shows. S6 and S7 fly the lander through a
second fault during a resync and through two lost replicas.

## The campaign

The demo shows each scene with one seed. The campaign asks the same
question two hundred times with faults nobody picked. For each seed, one
to three faults are drawn from the seed alone: a flipped bit of the
service's state, a flipped bit of one reply, a crash or a hang, at a tick
from 20 to 419, in one of the three slots. A flipped bit of the state can
be any of its 128 bits, so many flips land where they change nothing; those
are counted, not left out. Then three landers fly at once with that seed
and those faults: protected by `tmr_proxy` (with the scrub on, every 10
requests), restart-only (one service, restarted if it dies), and
unprotected.

```bash
make campaign      # seeds 1 to 200 on the VM; writes the transcript, a CSV and the report into reports/
```

Seeds 1 to 200, as they came
([reports/campaign-20261128-f0dac82.md](reports/campaign-20261128-f0dac82.md),
with one row per seed and configuration in the CSV beside it). 419 faults
were planned: 104 flips of the state, 101 flips of a reply, 105 crashes and
109 hangs. Of the 104 flips of the state, 59 change no answer when they are
injected alone (worked out in the host model for every flip).

| | Protected (tmr_proxy) | Restart-only (one service, restarted if it dies) | Unprotected |
|---|---|---|---|
| Runs | 200 | 200 | 200 |
| Faults that struck | 412 | 358 | 292 |
| Soft landings | 194 | 95 | 38 |
| Hard landings | 6 | 97 | 155 |
| Crashes | 0 | 8 | 7 |
| Landings on the backup law (soft or hard) | 6 | 96 | 155 |
| Runs with a wrong answer delivered | 0 | 135 | 75 |
| Wrong answers delivered | 0 | 32,995 | 12,897 |
| Runs with a request refused | 6 | 155 | 155 |
| Requests refused (ticks without an answer) | 842 | 14,345 | 26,435 |
| Runs that flew the trajectory of the fault-free descent | 194 | 23 | 22 |

Soft landing, hard landing and crash are the simulator's words for the
speed at touchdown (above, "How a landing is named").

Read with care:

- The protected lander was never given a wrong answer, in any of the 200
  runs. The design's rule is that the proxy delivers no answer that two
  replicas did not give identically, and this is the row that tests it.
- It did not land softly every time. In 6 runs (seeds 32, 37, 98, 104, 135
  and 153) a second fault came before the first was repaired, or two faults
  struck the same request; fewer than two replicas were left to agree, the proxy refused 842 requests instead of
  guessing, and the lander landed hard, on its backup law. Two faults at
  once are outside what three replicas cover.
- A fault strikes only a service that is alive at its tick, so fewer faults
  struck the two comparison landers: a service that has hung takes nothing
  more. Their rows are therefore not the same faults in fewer runs; they
  are the same schedule meeting a service that was already gone.
- Restart-only crashed in 107 of the 200 one-flip runs above but in only 8
  of these 200. Every one-flip run flips one of eight bits of the integral
  term, chosen because a flip there changes the answers, four of them bits
  that crashed the lander every time, and the service stays up to give
  those answers to the ground; in the campaign only 104 of the 419 faults
  are flips of the state, drawn from all 128 bits, and 59 of those change
  no answer.
- Restart-only against unprotected is not a ranking. Under the restarter the
  service comes back after a crash, which more than doubles the soft
  landings (95 against 38), and the service that comes back has lost its
  state: more runs took wrong answers (135 against 75) and more wrong
  answers were delivered. A hang it cannot see at all. One of its landings
  was flown to the ground by guidance and was hard all the same.
- Of the 358 replicas the proxy took out, 138 were found by the vote on an
  answer, 107 by the request deadline, 103 by the death of the process and
  10 by the state scrub, before the flipped bit had changed any answer.
  345 were brought back with the state of the two others.
- Half of the flips of the state landed in its tick or its phase, which
  every request writes anew. They changed nothing and nothing found them;
  the report lists them by field.

The pace is a setting of the campaign, one tick every 5 ms
(`CAMPAIGN_PACE`). A faster pace lets more second faults arrive before the
first is repaired.

## The second demo: an infusion pump simulation

**This is a simulation.** It is not a medical device, it is not based on
any device, and it makes no claim to meet any standard. It is here for two
reasons: it is an example from the category this entry is in (Robotics &
Medical), and it shows the proxy in front of a second service **unchanged**:
`tmr_proxy` and `libtmr_replica` are the same programs and the same library
that run the lander, not a line of either was changed for it.

```bash
make demo-pump     # five scenes, in a terminal of 100 columns by 34 rows or larger
make sweep-pump    # scenes 2 to 5 for seeds 1 to 20, in all three configurations, with a table
```

A **dose service** (`demo/pump/dose_svc.c`) holds the prescription, 50 mL at
45 mL/h, and its own count of the volume delivered so far. Each tick the
pump's client (`pump_sim`) sends it the flow the pump measured during the
last tick and gets back the rate to run: stepped up at the start, the
prescribed rate in the middle, slower over the last of the volume, and 0
once the prescription is in. The simulated pump keeps the true volume. The
service keeps state from one tick to the next, the count, so a replica that
is restarted must be given it, as the lander's guidance must be given its
integral term. A service that starts again from nothing would deliver the
whole prescription again (the host test checks, for seed 1, that a start
from nothing at any tick from the 26th on ends in an over-infusion).

The client is the same program for every pump, with the same seeds and the
same faults, in the same three configurations as the lander: protected
(`tmr_proxy` and three replicas), restart-only (one `dose_svc` under the
demos' restarter, which starts it again when its process ends), and
unprotected. It checks every answer against an oracle, its own
fault-free copy of the dose law. **On any error from the dose service the
client stops the pump, raises an alarm, and stays stopped.** There is no
backup law here: a pump that cannot trust its rate stops.

**How an infusion ends.** In four words, with the limits defined in one
place, `demo/pump/pump.h`:

- **OVER-INFUSION**: the true volume went more than 5 % above the
  prescription, or the pump ran more than 10 % faster than the prescribed
  rate on any tick. The run does not end at that limit: the pump runs on
  until its service says the infusion is done, and the volume that is
  reported and shown is what was truly given.
- **STOPPED WITH ALARM**: the client stopped the pump on an error.
- **UNDER-INFUSION**: the infusion ended more than 5 % below the
  prescription.
- **DELIVERED AS PRESCRIBED**: none of these.

**These limits are the simulation's own**, chosen for this demo. They are
not a clinical standard and are not taken from one.

**The cap.** A dose service that has lost its count, or whose prescribed
volume has become very large, would run on without end. The simulation
itself ends a run when the pump has given three times the prescribed
volume, 150 mL, and says so: `capped=1` in the pump's last line, and on the
screen "STOPPED AT THE SIMULATION'S CAP", with "3 times the prescription"
under it. A run is also ended after 1,300 ticks (`PUMP_MAX_TICKS`), which
is more than a run at the prescribed rate takes to reach the cap: it ends
only a run that is slower, such as one whose service orders a rate of 0 for
ever. Below those two limits nothing ends a run but the service or an alarm.

On the screen: DELIVERED AS PRESCRIBED in green, STOPPED WITH ALARM in
yellow, UNDER-INFUSION in red, OVER-INFUSION in white on red. Under the word
one plain line gives the numbers ("ran at 3.0 times the prescribed rate",
"gave 115.5 mL of 50.0 mL prescribed"), and under that a line says what went
wrong. The seed is on the caption bar, and the PROXY's word above the group,
as for the lander.

A pump that gives too much or runs too fast has a red bar from that tick
on, and the volume it has given turns red once it is past the limit. A pump
that ran too fast can end with exactly the prescribed volume; so that its
last picture does not look like a success, its rate row keeps the highest
rate it ran, in red ("peak 137.2 mL/h"), beside the prescribed rate.

The first four scenes match the lander's; the fifth is for the state scrub:

1. **No faults.** Both pumps deliver as prescribed, along the same
   trajectory.
2. **One flipped bit** in the dose service's state, at a tick from 60 to 99.
   The bit is drawn from all 192 bits of the state, so most flips change
   little or nothing. The service stays up, so the restarter has nothing to
   restart. The scene runs seed 4, which is chosen: it is the first seed in
   which that one flip ends in an over-infusion for a pump that has nothing
   to check its service. There the flip is in the prescribed rate, the
   service orders three times the rate, and both comparison pumps
   over-infuse by rate while their service answers every tick. They end
   with 50.0 mL of 50.0 mL, a red bar and "peak 137.2 mL/h". The caption
   says how often such a run over-infuses: "Restart-only over-infused in 42
   of 200". On the right the vote finds the replica at the tick of the flip
   and it is replaced, with the count.
3. **A crash, and later a hang.** The two comparison pumps stop with an
   alarm at the crash. The restarter starts the restart-only service again, and the
   screen shows the count it starts with: 0 mL, against what the pump had
   already given. On the right both faults are masked and the infusion is
   delivered as prescribed.
4. **Two faults that overlap:** a flipped bit of the prescribed rate, and
   three ticks later, while that replica is still being replaced, a hang in
   a second one. The proxy refuses to answer, and the protected pump stops
   with an alarm, with no wrong answer. The two others stop with an alarm
   at the hang, after wrong answers.
5. **A hidden flip, and the scrub.** One flipped bit of the prescribed
   volume, at a tick from 60 to 99, the bit drawn from its 32. The service
   reads the volume only near the end of the infusion, so no answer shows
   the flip for hundreds of ticks, and the vote cannot see it. Here the
   protected group runs with the scrub on (`tmr_proxy -s 10`, shown in the
   panel's title, with the count of scrubs under the replicas). Within ten
   requests the scrub finds that one replica's state differs from the two
   others', takes it out and resyncs it, while every answer so far has been
   right on both sides ("r0 out: a scrub found its state differed from the
   other two, before any answer was wrong"). The comparison pumps get their
   first wrong answer where the infusion should have slowed down, and run
   on: the flipped bit of seed 1 adds 65,536 uL to the prescribed volume,
   and they give 115.5 mL of 50 mL before their service says it is done.
   The scene runs seed 1, chosen by its own
   rule: the first seed in which this flip, alone, ends in an over-infusion
   and changes no answer for at least 100 ticks after it struck. The
   caption says how often such a flip over-infuses: "Restart-only
   over-infused in 116 of 200".

**The scrub is on in scene 5 only.** In scene 2 it would show nothing: the
flip of seed 4 changes the very next answer, and the vote finds it first.

**How often the flips of scenes 2 and 5 over-infuse.** One flipped bit alone,
as each scene draws it, for each of seeds 1 to 200, in all three
configurations at once. The captions take their counts from the host model
(`pumpctl -n 1 200`), which gives the same numbers as these runs on the
target.

Scene 2 ([reports/pump-sweep-20261128-f0dac82-oneflip.txt](reports/pump-sweep-20261128-f0dac82-oneflip.txt)):

| Configuration | Runs | Delivered as prescribed | Under-infusion | Over-infusion | of them ended by the cap | Most given, uL | Stopped with alarm | Runs with wrong answers | Wrong answers | Restarts |
|---|---|---|---|---|---|---|---|---|---|---|
| protected (tmr_proxy) | 200 | 200 | 0 | 0 | 0 | 50,000 | 0 | 0 | 0 | 101 |
| restart-only (one service, restarted if it dies) | 200 | 125 | 33 | 42 | 14 | 150,121 | 0 | 101 | 17,853 | 0 |
| unprotected | 200 | 125 | 33 | 42 | 14 | 150,121 | 0 | 101 | 17,853 | 0 |

Scene 5, with the scrub on for the protected group
([reports/pump-sweep-20261128-f0dac82-scene5.txt](reports/pump-sweep-20261128-f0dac82-scene5.txt)):

| Configuration | Runs | Delivered as prescribed | Under-infusion | Over-infusion | of them ended by the cap | Most given, uL | Stopped with alarm | Runs with wrong answers | Wrong answers | Restarts |
|---|---|---|---|---|---|---|---|---|---|---|
| protected (tmr_proxy, -s 10) | 200 | 200 | 0 | 0 | 0 | 50,000 | 0 | 0 | 0 | 200 |
| restart-only (one service, restarted if it dies) | 200 | 68 | 16 | 116 | 90 | 150,125 | 0 | 200 | 82,337 | 0 |
| unprotected | 200 | 68 | 16 | 116 | 90 | 150,125 | 0 | 200 | 82,337 | 0 |

In both, restart-only and unprotected are the same in every run: the
service stayed up. In scene 2, 99 flips changed no answer, and the
protected group, without the scrub, did not notice them either; those
infusions were delivered as prescribed everywhere. In scene 5 every flip
changes the state that is compared, and the protected group replaced the
replica in all 200 runs.

"Of them ended by the cap" counts the over-infusions that the simulation
itself ended, at three times the prescription; the others were ended by
their own service. "Most given" is the largest true volume of any run in
the row. An over-infusing pump runs on until one of the two ends it, and
its wrong answers are counted to that point.

Scenes 2 to 5 over seeds 1 to 20, every scene with the same seed, as they
came ([reports/pump-sweep-20261128-f0dac82.txt](reports/pump-sweep-20261128-f0dac82.txt), `make sweep-pump`):

| Scene | Configuration | Runs | Delivered as prescribed | Under-infusion | Over-infusion | of them ended by the cap | Most given, uL | Stopped with alarm | Runs with wrong answers | Wrong answers | Restarts |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 2 | protected (tmr_proxy) | 20 | 20 | 0 | 0 | 0 | 50,000 | 0 | 0 | 0 | 12 |
| 2 | restart-only (one service, restarted if it dies) | 20 | 13 | 2 | 5 | 0 | 52,048 | 0 | 12 | 602 | 0 |
| 2 | unprotected | 20 | 13 | 2 | 5 | 0 | 52,048 | 0 | 12 | 602 | 0 |
| 3 | protected (tmr_proxy) | 20 | 20 | 0 | 0 | 0 | 50,000 | 0 | 0 | 0 | 40 |
| 3 | restart-only (one service, restarted if it dies) | 20 | 0 | 0 | 0 | 0 | 26,292 | 20 | 0 | 0 | 20 |
| 3 | unprotected | 20 | 0 | 0 | 0 | 0 | 26,292 | 20 | 0 | 0 | 0 |
| 4 | protected (tmr_proxy) | 20 | 0 | 0 | 0 | 0 | 17,156 | 20 | 0 | 0 | 0 |
| 4 | restart-only (one service, restarted if it dies) | 20 | 0 | 0 | 6 | 0 | 17,537 | 14 | 20 | 60 | 0 |
| 4 | unprotected | 20 | 0 | 0 | 6 | 0 | 17,537 | 14 | 20 | 60 | 0 |
| 5 | protected (tmr_proxy, -s 10) | 20 | 20 | 0 | 0 | 0 | 50,000 | 0 | 0 | 0 | 20 |
| 5 | restart-only (one service, restarted if it dies) | 20 | 8 | 4 | 8 | 6 | 150,119 | 0 | 20 | 5,897 | 0 |
| 5 | unprotected | 20 | 8 | 4 | 8 | 6 | 150,119 | 0 | 20 | 5,897 | 0 |

- In scene 3 the restart does not help the pump: the client
  stopped at the crash, as it must on an error, and the service that came
  back had a count of 0. Had the pump gone on with it, it would have
  delivered the prescription again.
- In scene 4 every pump stops with an alarm or over-infuses first. The six
  over-infusions of the comparison pumps are flips of the top one of the
  eight bits, which doubles the rate for the three ticks before the hang.
  The protected pump never got a wrong answer.

Test S25 runs the five scenes in all three configurations without the
screen and checks the mechanisms above, in scene 5 among them that the
scrub took the replica out before any answer was wrong; it requires each
comparison pump's run to be the one the host model gives for that flip,
and it runs one pump into the cap. Test S26 runs scenes of both demos by
the demos' own scripts with the screen drawn into a file, and reads the
last picture: the red bar and the peak rate, the true volume, the cap's
two lines, the scrub's line, the PROXY's row, and that every scene begins
by clearing the terminal.

## Running the proxy on your own service

On the QNX target, with `tmr_proxy` and the service program in the current
directory:

```bash
./tmr_proxy counter ./counter_svc &
```

starts three replicas of `counter_svc` and serves them under the name `counter`.
Each replica is given its own name as its last argument (`counter.r0.g1`,
`counter.r1.g1`, `counter.r2.g1`); a restarted replica gets the next generation
(`counter.r1.g2`). Clients open `counter` and cannot tell that there are three.

| Option | Meaning |
|---|---|
| `-d <ms>` | Request deadline (below). Default setting 100 |
| `-r resync`, `-r stateless` or `-r off` | What becomes of a replica that was taken out (below). Default `resync` |
| `-R <ms>` | Resync deadline: a state copy that is not finished this long after it began is given up, and a replica that owes an answer then is taken to be faulty. The copy begins when the requests that were open have been answered; that wait is bounded by the request deadline and not counted here. Default setting 1000 |
| `-n <count>` | Restart budget: starts of one slot in a row without the new replica giving one right answer, after which the slot is left FAILED. Default 5 |
| `-t <ms>` | Start deadline: a replica that is not connected this long after its start was ordered is killed. Default setting 2000 |
| `-P <prio>` | Priority at which the proxy handles deadlines and deaths; clients are expected to run below it. Default 50 |
| `-b <prio>` | Base priority of the replicas; the worker sends a request at its client's priority. Default 5 |
| `-s <n>` | State scrub: every n requests, compare a digest of the state of all three replicas (below). Default setting 0: no scrub |
| `-u <uid>[:<gid>]` | The user and group the proxy and its replicas run as when the proxy is started as root (below). Numbers; neither may be 0. Default 990:990 |

The three deadlines are settings: what the proxy is told to wait before it
gives up on a replica. They are configuration, chosen by whoever runs the
proxy, not measurements and not timing claims. Two limits follow from them
and are settings in the same sense: the proxy ends itself if it has taken no
request for twice the sum of the request deadline and the resync deadline,
and one second more (2,200 ms with the default settings, plus that second; see "What
this does not do"), and the demo's lander waits 2,500 ms for an answer before
it flies a tick by its backup law. That is longer than the deadlines let a
request wait with the default settings (one request deadline and one resync
deadline, 1,100 ms, and the time until a killed replica is collected); no test measures the
longest wait.

### Restart, and what the service must do for it

`-r resync`, the default. The new replica is given the state of the two that
kept running, and only then votes again. For that the service has to give
and take its state. It links `libtmr_replica.a` and adds one call to its
receive loop and two functions ([include/tmr/replica.h](include/tmr/replica.h)):

```c
static const tmr_replica_ops_t ops = { my_get_state, my_set_state, &my_state, 0 };
...
rcvid = MsgReceive(chid, &msg, sizeof msg, &info);
if (rcvid > 0 && tmr_replica_filter(&ops, rcvid, &msg, (size_t)info.msglen)) {
    continue;                /* it has been answered: the proxy's own message, or one from somebody else */
}
```

`get_state` must write the same bytes on every replica that holds the same
state, and the state must fit into 64 KiB. `demo/counter/counter_svc.c` and
`demo/lander/guidance_svc.c` are complete examples. The proxy takes the state
from both healthy replicas, requires the two to be byte-identical, installs
it in the new replica and reads it back before the new replica may vote.
While the state is copied the proxy takes no request: clients that send in
that time wait and are served afterwards, each request exactly once.

The proxy asks each replica with a PING while the group forms. If the service
does not answer it as the library does, the proxy says so in its log
(`state contract: ...`), shows `state_contract=no` in the status file and
behaves as with `-r off`. It never restarts a replica it cannot give the
state to.

`-r stateless` tells the proxy that the service keeps nothing from one
request to the next; a restarted replica votes again as soon as it is
connected. Do not use it for a service that keeps state: two fresh replicas of
such a service agree with each other, so after two restarts the group could
deliver a wrong answer with a majority behind it. The proxy cannot check this
declaration.

`-r off`. A replica that was taken out stays out and the group goes on with
two.

### The state scrub

A flipped bit in one replica's state is found by the vote only when it
changes an answer, and some never do, or not for a long time. With
`-s <n>` the proxy looks for it: every n requests it stops taking requests,
lets the open ones finish, asks each of the three replicas for a 64-bit
digest of its state (`DIGEST`, answered by `libtmr_replica`), and votes on
the three digests. A replica whose digest differs from two that agree is
taken out, replaced and given the state of the two others, before its state
has shown in any answer. If no two digests agree, the proxy does not guess:
`SAFE_STOP`.

It costs what a state copy costs: clients that send while the three digests
are fetched wait until they are in. It needs `-r resync` and the library;
it is made only while all three replicas are healthy and only in a group
that receives requests; and two replicas that hold the same wrong state
outvote the right one, in a scrub as in a request. It is off unless `-s` is
given. Turn it on for a service whose state can be wrong for a long time
before an answer shows it, for example a total or a setting that is read
only now and then, and when a short pause of the clients every n requests
is acceptable. Test S23; `scrubs_completed` and `detect_scrub` in the status file.

### Who a replica answers

Each replica registers a name of its own, and the library does not assume that
only its proxy opens it. A message sent there is not voted on: a `SET_STATE`
sent to each of the three names would change all three states alike. So a
replica that links `libtmr_replica` answers one process only, the one that
started it, which is its proxy: the library reads who sent each message with
`MsgInfo()` and refuses every other sender with `EPERM`. A service that is to
run on its own, without a proxy, sets `any_sender`; it then answers its own
requests from everybody, but still takes the control messages (`PING`,
`GET_STATE`, `SET_STATE`, `DIGEST`), and so a new state, only from the process
that started it. A client that sends a control message to the proxy is refused
with `EPERM` too. Tests S17 and S19. With `-k` the state can also be read by
other processes of the proxy's security type (a limit, under "A proxy that is
started again" below).

### Not root: the user, and the abilities that are kept

Neither the proxy nor a replica runs as root. Started as root, which is how
the demos, the tests and the image's boot check start it, `tmr_proxy` does
this before it creates anything: it denies itself every QNX process-manager
ability except the five below, locks them all so that none can be had back,
and takes a user that is not root for good (`-u`, by default uid 990 and
gid 990; real, effective and saved ids, and no other group). Its replicas
are started by it and so run as that user too. The three services here
(`counter_svc`, `guidance_svc`, `dose_svc`) make the same call when they
start, behind the proxy, on their own or under the restarter, and keep one
ability. The call is `tmr_drop_root()` in `libtmr_replica`
([include/tmr/privilege.h](include/tmr/privilege.h)); your own service can
make it.

| Ability | Held by | What it is kept for |
|---|---|---|
| `PROCMGR_AID_PATHSPACE` | the proxy | `resmgr_attach()` of `/dev/tmr/<group>/status` and `/dev/tmr/<group>/ctl` |
| `PROCMGR_AID_PUBLIC_CHANNEL` | the proxy and every replica | The channel that clients, or the proxy, connect to, and its name (`ChannelCreate()`, `name_attach()`) |
| `PROCMGR_AID_SPAWN` | the proxy | `posix_spawn()` of the replicas, at the start and after every fault |
| `PROCMGR_AID_PROT_EXEC`, `PROCMGR_AID_MAP_FIXED` | the proxy | Kept with `SPAWN`, for starting the replicas: S27 starts the proxy without each in turn and sees no group formed |

Nothing else is kept. In particular: no `PRIORITY`, and the proxy refuses a
supervisor or replica priority above 63 (`-P`, `-b`); a worker's change to the
priority of a client that runs above 63 is not checked. No `SETUID`, and no
ability to signal or look into the processes of another user.

- **It fails closed.** If the user cannot be taken or an ability cannot be
  set, the program ends before it serves. Test S27 leaves each of the five
  abilities out in turn (`TMR_TEST_WITHOUT`) and requires the proxy to end
  without serving: without `PATHSPACE` before it starts a replica, without
  `PUBLIC_CHANNEL` at its channel, and without `SPAWN`, `PROT_EXEC` or
  `MAP_FIXED` with no group formed and the service name never attached. On the
  image with the security policy, where `tmr_drop_root()` keeps neither
  `PROT_EXEC` nor `MAP_FIXED` for the proxy (below), it leaves out `SPAWN`
  only.
- **`-u 0` is refused.** There is no option to serve as root.
- **Started by a launcher as another user** (`on -u`),
  the proxy keeps that user, locks the five abilities as the launcher gave
  them and denies itself the rest. The launcher is to give it `PATHSPACE`
  (`on -u 990 -A nonroot,allow,pathspace ./tmr_proxy …`); S27 part 6 requires
  the proxy to end at its status file without it; S27 part 6 runs both on an image without the security
  policy. On the image with it, a launcher must give the proxy its type as
  well, and S27 part 6 checks only the refusal without it (S28 part 5 runs
  both).
- **The `ctl` file belongs to root**, mode 0200, not to the proxy's user,
  because that user is the replicas' user too: owner and mode are chosen so
  that a replica is given no write access to it. The status file is for
  everybody to read.
- **The demos' clients have a user of their own.** `lander_sim` and `pump_sim`
  take uid 991 and gid 991 when they start and keep no ability at all. That
  user is neither root nor the services' user, so that a client shares no user
  with the proxy, its replicas or the `ctl` file (S27 part 7). The two dashes,
  `faultctl`, `pumpctl` and the tests' tools run as whoever starts them.
- **What a replica is left with.** Of the proxy's five abilities our code
  marks only `PUBLIC_CHANNEL` to be inherited by what it spawns. A replica
  program that does not call `tmr_drop_root()` itself still runs as the
  proxy's user, and the proxy takes no further ability away from it. The three
  services here make the call and hold `PUBLIC_CHANNEL` alone. The security
  policy below does not change this.
- **One user for the proxy and its three replicas.** Nothing in this design
  keeps them from signalling each other. A replica that kills its proxy or the other replicas is a fault in
  more than one place, which the fault model does not cover; a user for each
  replica would need more abilities in the proxy, and is not built.
Test: S27 (the users and abilities of every process, read with `pidin`;
what other users may do; each ability left out).

### With a security policy: types for the proxy and its replicas

`make image` puts a QNX security policy into the image,
[image/tmr.secpol](image/tmr.secpol), and the image loads it at every boot.
The policy names the proxy and what the proxy starts, and leaves every other
process of the image as it is.

| Type | Which process | How it gets the type |
|---|---|---|
| `tmr_proxy_t` | `tmr_proxy` | It takes the type itself when it starts, before it gives up root. A launcher may give it instead (`on -T tmr_proxy_t`) |
| `tmr_replica_t` | Every process the proxy starts, whatever the program is | From the policy, at the spawn. No code and no option of the service is involved |

Every other process, the demos' restart-only services among them, has no
type of this policy.

What our policy file configures, whatever the programs do:

- **Who may connect to a replica.** Of the two types, only `tmr_proxy_t` has
  a rule to connect to a channel of `tmr_replica_t`. What S28 part 3 shows,
  for a service that does not link `libtmr_replica` and checks nothing
  itself: a process that is not root, a process of the services' own user and
  a process of the replicas' own type are refused at the connection; root
  without a type connects (the first limit below).
- **Where each may attach.** The proxy under `/dev/tmr` and at a name; a
  replica at a name; neither anywhere else (S28 part 4).
- **What the proxy may become and start.** A user that is not root, and
  processes of the replicas' type only.
- **The policy file gives each type a bounded set of abilities**, also for a
  program that denies itself nothing. The programs still deny and lock what they do not need,
  as they do without a policy, and end with less than the type allows:

| | Without a policy | With the policy |
|---|---|---|
| The proxy | `PATHSPACE`, `PUBLIC_CHANNEL`, `SPAWN`, `PROT_EXEC`, `MAP_FIXED` | `PATHSPACE`, `PUBLIC_CHANNEL`, `SPAWN`, and from the policy `SETTYPEID` and `CHANNEL_CONNECT`, each for the replicas' type alone |
| A replica that links the library | `PUBLIC_CHANNEL` | `PUBLIC_CHANNEL` |

It fails closed here too: if the policy names the proxy and the proxy cannot
take its type (it was started as a user that is not root and was given no
type), it ends before it serves.

**On an image without the policy** (`scripts/image.sh --no-policy`)
nothing of this section applies, and the programs do what the section above
says, with one loss: `-k` needs the policy and is refused without it
([below](#a-proxy-that-is-started-again--k)). The lander demo then runs
four scenes, S22 leaves the fifth out, S32 checks that refusal, and S30,
S31, S33 and parts 3 and 4 of S35 have nothing to check.

What the policy does not do, and when each limit still applies:

- **The policy does not cover root without a type.** The policy names the
  proxy and its replicas only: the shell, the tests and the system's own
  services have no type of it. A replica that links the library refuses such a
  sender itself, as it does without the policy. A replica of a service without
  the library has no check of ours against root without a type, on an image
  with the policy; on an image without it, no check against anybody (see the
  limits below). S28 part 3 checks this limit as one.
- **It leaves a replica that denies itself nothing every ability the policy
  allows its type** (S28 part 3 reads its abilities: SPAWN among them). Link the
  library and call `tmr_drop_root()`.
- **The image loads it at the end of its boot** (`image/post_start.custom`),
  after the system's services have started.
- **One more type, not ours:** `sshd_privsep_t`, kept for the image's `sshd`.

Test: S28, and five checks of the image's boot check. On an image without
the policy S28 says so and checks only that the programs run without a type.

### Watching the group

```bash
cat /dev/tmr/counter/status      # mode, configuration, counters, and each replica's state, generation, pid and name
slog2info -b tmr_proxy           # the event log
```

The proxy writes every event to the slog2 buffer set `tmr_proxy`: faults and
refusals with severity WARNING and code 1, everything else with severity INFO
and code 0 (`tmr_warn()` and `tmr_log()` in `src/proxy/log.c`).

The status file is a QNX resource manager inside the proxy: read-only text,
one `key=value` per line. `mode` is `STARTING` until all
three replicas are up, then `TRIPLEX`, `DUPLEX` with two in the vote, and
`SAFE_STOP` once fewer than two were left. `SAFE_STOP` stays until an
operator ends it (next section).

### The operator's file

Two things the proxy never undoes by itself: a slot it has given up
(`FAILED`, after five starts in a row without a right answer), and
`SAFE_STOP`. Both wait for a person. Beside the status file there is a
second one, write-only and for root (not for the proxy's own user: see "Not
root" above), that takes one command per write:

```bash
echo reset > /dev/tmr/counter/ctl          # a FAILED slot may be started again; in SAFE_STOP: form the group anew
echo "restart 1" > /dev/tmr/counter/ctl    # replace the replica in slot 1, or start a FAILED slot 1 again
```

- `restart <slot>` on a healthy replica takes it out and brings a new one in
  with the state of the two others, exactly as after a fault, except that
  no fault is counted. It is carried out only when all three replicas are
  healthy and a replica that is taken out can come back; otherwise it would
  leave the group with two for good, or with fewer than two to agree, and
  the proxy refuses it.
- `reset` in `SAFE_STOP` **gives up the state the service had.** Fewer than
  two replicas could be trusted, and a command does not change that, so the
  proxy stops whatever is left and starts three new replicas, as it does
  when it starts itself; the service begins from its initial state. Clients
  keep their connections and are refused until all three are healthy. If
  the three cannot be started, the proxy says so and stays in `SAFE_STOP`.
- A write succeeds when the text is a command; the file is a resource
  manager that hands the command to the voter as a pulse, so the voter stays
  the only thread that changes the group. Whether the voter carried it out
  or refused it is in the log (`operator: …`) and in the counters
  `ctl_accepted` and `ctl_refused`; `reset_in_progress` shows a reset that
  is going on. Test S24.

### Updating one replica at a time

A third command names another program file for one slot:

```bash
echo "program 1 /opt/new/counter_svc" > /dev/tmr/counter/ctl    # slot 1's next replica is started from this file
echo "restart 1" > /dev/tmr/counter/ctl                        # replace slot 1's replica now
grep -E '^mode=|^replica\.1\.' /dev/tmr/counter/status         # TRIPLEX again, and replica.1.agreed rising
```

`program <slot> <path>` starts nothing. The slot's next replica, whenever one
is started, runs that file with the arguments of the proxy's command line;
`restart <slot>` then replaces the slot's replica as it always does, with the
state of the two others. An update of the service is three such rounds, one
slot at a time. The vote is what tries the new program: its answers are
compared byte for byte with the old program's, and it has to take the old
replicas' state and give exactly that back before it votes at all.

- **It only suits an update that changes no answer and no byte of the
  state**: a change of speed or of logging, a correction on a path the
  requests do not take. A new program that answers differently is voted out
  at its first such answer, started again, voted out again, and its slot is
  left `FAILED` after the restart budget. One whose state has another size
  never gets as far as a vote: the state copy is given up each time, and the
  slot ends `FAILED` as well. No client is given a wrong answer in either
  case, and `program <slot> <old path>` followed by `restart <slot>` brings
  the old program back.
- **The group has less fault cover while one replica is on trial.** While
  the slot's replica is being replaced the group runs on two, and a fault in
  either of those is then a second fault: `SAFE_STOP`. A new program that
  fails leaves the group on two until the operator has put the old one
  back. An update of all three slots goes through that three times.
- **Once two slots run the new program, the new program is the majority.**
  Where the two programs differ it is then the last old replica that is
  voted out. The proxy does not prevent that; the first slot is the trial,
  and its `agreed` count is what to look at before going on.
- The command is carried out only when `restart` of that slot would be: all
  three replicas healthy in a group whose replicas can come back, or the slot
  `FAILED`. Otherwise it is refused and changes nothing. The path must be
  absolute and name a file that can be run; a write that names none fails.
- The program stays the slot's: a replacement after a fault, and the new
  replica of a `reset`, are started from it too. The status file names it
  (`replica.<slot>.program`) for a slot that was given one and for no other.
- The proxy's own program is not updated this way, and a proxy that is
  started again starts every slot from its command line.

Test S24 part 7, with two other builds of the counter service: one that
answers differently and one whose state is longer.

### A proxy that is started again: `-k`

Off by default. Without `-k` nothing in this section applies: the proxy is
the single point of failure the fault model names, and a new proxy does not
use the replicas an old one left.

```bash
tmr_proxy -k /var/tmr/counter.record counter ./counter_svc
```

With `-k <record file>`, and a launcher that is to start the proxy again when
it ends (the demo configures `slm` with `<SLM:repair>restart</SLM:repair>`),
one more fault is
covered: **a proxy that crashes**. The proxy writes to the record what the
group is: which replicas hold the state, and whether the group is in
`SAFE_STOP`. A proxy that is started with that record after the one before it
was killed **does not adopt the replicas it finds**. It

1. asks each replica that held the state for a digest of it, and for the
   state itself;
2. takes the state that two of them agree on. If fewer than two agree, it
   begins in `SAFE_STOP` and starts nothing;
3. starts three new replicas, gives each that state, and reads it back from
   each, byte for byte;
4. writes to the record that the new three are the group, and only then
   stops the old ones;
5. attaches the service name. The group is `TRIPLEX` again.

A process is stopped only if it is the one the record names: the process
behind the replica's name must have the pid in the record. One that cannot
be checked is left alone, and the log says so.

**What it needs.** The proxy says which of these is missing and does not
start:

- `-r resync`, the default, and a service that links `libtmr_replica`;
- the image with the security policy. A replica must let the proxy after a
  restart, which did not start it, read its state, and it tells such a
  reader by the sender's security type: it gives its state to any process
  of the proxy's type, and to no other (a limit, below);
- a start as root. Under `slm` that is `<SLM:type>tmr_proxy_t</SLM:type>`
  and no `<SLM:user>`. The proxy opens the record while it is root and then
  gives up root as it always does;
- a record that is root's, with mode 0600, in a directory that is root's and
  that nobody else may write. The proxy makes the file if it is not there. These
  modes are chosen so that a replica, which runs as the proxy's own user, is
  given no access to the record. The directories above that one are the operator's care;
- a record that can be read. A file that holds no whole copy is refused: it
  might have said `SAFE_STOP`;
- a record that is this service's. The record names the service it was
  written for. A proxy that is given the record of another service ends and
  has not written to it. With `-k` the service name may hold only letters,
  digits and `. _ / -`. With `-k` and without, it is at most 96 characters,
  and a longer one is refused at start (S35).

One proxy for a service at a time: a second one ends with status 3 and has
changed nothing.

**What a client must do** when the proxy dies, with or without `-k`:

1. Treat an error on a request as "no answer", never as "not done". The
   request that was in flight when the proxy died is applied if two replicas
   had applied it, and not otherwise; the client is not told which.
2. Close the connection and open the name again; while the name does not
   exist, try again. Then it is served as before, or refused with `EIO` if
   the take-over ended in `SAFE_STOP`.
3. Have a time limit of its own on every request (the fault model says why).
4. Have something to do meanwhile, and when the answer is `SAFE_STOP`.
5. Send a request again only if the service may apply it twice.

The three clients here each do this in their own way:

- `counter_client -K` opens the name again and accepts either outcome for
  the one request without an answer, shown by its next answer; anything else
  is a wrong answer;
- `lander_sim` flies by its backup law while guidance does not answer, and
  returns to guidance when it answers again. With `-K` its oracle follows
  the requests the service was given: it keeps both possibilities for the
  request without an answer;
- `pump_sim` stops with its alarm and stays stopped. With `-K` it looks for
  the service again and says that it is there, and sends nothing: a request
  that adds to a count is not sent twice, and a person compares the two
  counts before the infusion goes on.

**What this covers, and what it does not.**

- It covers a proxy whose **process ends**: killed, or crashed.
- It does not cover **a proxy that hangs**. Its process still exists, so
  `-k` never comes into play. The clients' own time limits are what is
  left.
- It does not cover **a proxy that is alive and wrong**. Nothing checks the
  proxy: a proxy that votes wrongly or changes an answer on its way is
  outside the fault model, with `-k` as without.
- **The proxy dies while a replica is hung** is two faults. Until the hung
  replica is gone, the proxy does not take the group over: a proxy that is
  started meanwhile ends with status 3, as a second proxy for the service
  does. The client is not to count on an answer or an error, and falls back by
  its own time limit. No client is given a wrong answer (S32 parts 4 and 5,
  under both demo clients). When the hung replica is gone, the next start
  takes the state over.
- **The proxy and one replica die together**: the two that are left agree,
  and the group is taken over. **The proxy and two replicas**: `SAFE_STOP`.
- **A group that was running on two replicas** when the proxy died is taken
  over only if the two agree. If a request was in flight that one of them
  had applied, they differ, two that differ are not a majority, and the group
  ends in `SAFE_STOP`.
- **`SAFE_STOP` is kept across restarts.** It is written to the record before
  the first request is refused for it, and every proxy that is started with
  that record begins in `SAFE_STOP`, asks no replica and starts none, until
  an operator writes `reset`. The reset forms a new group from the service's
  first state, as it does without `-k`: the state is given up.
- **A proxy that dies at every take-over** is not started for ever. Its
  starts are counted in the record; after as many in a row as the restart
  budget (`-n`, default 5, the same number that is each slot's restart
  budget) without one request decided in between, the next proxy begins in
  `SAFE_STOP`, with the reason `restart_budget`. Only starts that find a
  group to take over are counted. A proxy that dies while it forms a new
  group, when there is no state yet, is limited by its launcher alone.
- **A proxy that ends by an error of its own** ("fatal" in its log) while it
  serves stops its replicas and leaves `SAFE_STOP` in the record. Three
  exits leave no `SAFE_STOP`. A fatal error while a group is being formed or
  taken over writes nothing for it: the next proxy forms the group anew, or
  takes it over again. An orderly stop writes that the group has ended. And
  a proxy whose worker's pulse to the voter, or whose voter's own receive,
  fails with `ENXIO`, `ESRCH` or `EBADF` ends as a killed proxy does: it
  writes nothing to the record and stops no replica, and the proxy after it
  takes the state over. If that happened again after every take-over, only
  the launcher's own limit on restarts would stop it.
- **Nothing here stops a replica from signalling its proxy**, since both run as one user
  ("Not root" above). With `-k` a replica that kills its proxy causes a
  take-over, in which it is one of three and is outvoted if its state
  differs. One that does so again and again is stopped by the count of
  starts only if no request is decided between its kills; when requests are
  served in between, the count goes back to 0 each time, and only the
  launcher's own limit on restarts stops it (S31 part 5b). It cannot cause a
  wrong answer that way. It can stop the service.
- **Any process of the proxy's security type can read a replica's state.**
  With `-k` a replica gives its state, to read only (a digest of it and the
  state itself), to any sender that has the proxy's type `tmr_proxy_t`,
  also while its own proxy is alive: the proxy of another group, or any
  program a launcher starts with that type. Such a reader cannot change the
  state. Without `-k` only the replica's own proxy may ask for it.
- **It costs throughput.** With `-k` the proxy takes no further request while
  a replica has not answered the one before, so that the replicas never
  differ by more than one request. A replica that is slow, short of the
  request deadline, holds every client up for that long; without `-k` the
  proxy answers from the two others and takes up to three more requests
  meanwhile.
- **The record is written** when a replica is started, leaves the vote or
  joins it, and once after each start of the proxy; not for a request.
- An orderly stop (`SIGTERM`) of a proxy that serves stops the replicas and
  says so in the record; the next proxy forms a new group. An orderly stop in
  the middle of a take-over stops only the new replicas: the record still
  says that a take-over is under way, the old replicas keep the state, and
  the next proxy takes it over. A program named with `program <slot> <path>`
  is not in the record.

The status file has six more lines with `-k` (`keep_record`, `keep_phase`,
`keep_starts`, `keep_owners`, `keep_reason`, `takeovers`), and the log names
each survivor with its digest, the verdict, each new replica with what it
read back, the commit and each old replica that was stopped.

Tests S30 (the take-over), S31 (what goes wrong around it, the proxy dying
again at each of its steps among them), S32 (the refusals, who may read a
replica's state, the record, the hung replica) and S33 (the proxy killed at
random moments under load, mixed with faults in the replicas: no wrong
answer, and after every take-back the state is what the clients were told,
but for the one request that got no answer). The lander's fifth scene
shows it: `make demo` kills the single service and the proxy at one moment
there; the restarter starts the service again, and the proxy runs under `slm`,
which the demo's configuration tells to start it again.

### The request deadline is a lag bound

`tmr_proxy -d <ms>` counts from the moment the proxy gives a request its
place in the order, not from the moment the request reaches a replica, so it
limits how far one replica may fall behind the other two. A replica that has
not answered within it is killed and leaves the group; the client is answered
from the two that agree. Set it above the longest pause a healthy replica can
suffer on your system. The demo runs, and is recorded, with the default
setting; `DEMO_DEADLINE=<ms> make demo` sets another one for a machine on
which something else holds the replicas up for longer.

## What this does not do

The fault model above, and:

- **Determinism.** Replicas must answer identical requests with identical
  bytes, padding included, and must not read clocks or anything else that
  differs between replicas.
- **A pure state machine.** Anything a service does to the outside world
  (messages to other servers, device writes, files) would happen three times.
- **Configuration the service must accept.** It must take its registration
  name as an argument, so that three replicas can run.
- **One client.** Replicas see the proxy as their only client. Services that
  depend on the client's pid, credentials or connection are not supported.
- **Messages only.** `open`/`read`/`write` to a resource manager are not
  proxied; pulses sent by clients are not forwarded.
- **Reply status.** A service must not use −1 as a reply status: the proxy
  takes it for an error.
- **Reply buffers.** Bytes of the client's reply buffer beyond the service's
  real reply are set to zero.
- **Sizes.** A request may be at most 4,096 bytes; a longer one is refused with
  `EMSGSIZE`. Each replica is given a reply buffer of 4,096 bytes, or of the
  client's reply buffer if that is smaller, so **a longer reply is cut short**
  without an error: the client gets only its first bytes, and the vote compares
  only those (`TMR_MAX_REQUEST` and `TMR_MAX_REPLY` in `src/proxy/proxy.h`). A
  state must fit into one message of 64 KiB; a replica whose state is larger
  stays out.
- **One request at a time** is being decided. The worker sends each request at
  its client's priority, but does not raise an in-flight request of a
  lower-priority client when a higher-priority one arrives. Clients are
  expected to run below the proxy's supervisor priority.
- **The proxy does not let a client abandon a request in flight.** It answers
  a client that times out or is signalled only with the voted reply, at most
  one request deadline later.
- **Delays during a state copy.** Requests that arrive while a state is being
  copied wait until it is done.
- **Restart without state needs a declaration** (`-r stateless`) that the
  proxy cannot check. Under the default a replica is restarted only if the
  service links `libtmr_replica`; a service that does not answer unknown
  messages at all cannot be started under the default.
- **`EIO` means "no answer"**, not "not done". A request in flight when the
  second of two replicas is lost has been applied by the one that is left,
  and the client is told `EIO`.
- **Fixed control message type.** A service whose own messages carry the
  control type and magic number in the same places cannot run behind the
  proxy.
- **Services without the library are open** on an image without the
  security policy: a service that does not link `libtmr_replica` answers
  whoever opens its replicas' names, and a request sent to one of them is
  not voted on. On an image with the policy, the policy does not keep root
  without a type from doing that ("With a security policy" above). Pulses are never checked
  by the library; its check tells processes apart, not users.
- **The state scrub is off by default** (`-s`), sees only the state the
  service gives through `get_state`, looks every n requests and not in
  between, and is not made in a group of two or in a group that is asked
  nothing.
- **Two consequences of the restart budget.** It is given back only by a
  right answer to a request. In a group that receives no requests, a slot
  whose replica fails again and again is left FAILED at its sixth start,
  although each replica before passed its check. And if the two healthy replicas
  give different states, each try uses up a start of the slot being
  resynced; after five it is FAILED and the pair goes on, answering only
  while the two agree. Both are counted and logged.
- **The proxy ends itself** with `fatal: no request has been taken for …`
  if its intake has been closed longer than its two deadlines allow. Then
  something is being waited for that no deadline ends: a defect in the
  proxy, a machine that stood still for longer than the second of grace,
  or, with `-k`, a write of the record (`fsync()`) that took that long. An
  idle group, a group in
  `SAFE_STOP` and a group waiting for a replica to start are never ended
  for it (test S21).
- **`SAFE_STOP` and FAILED are ended only by an operator**, with a command
  written to the `ctl` file, or by restarting the proxy (with `-k` a restart
  of the proxy does not end `SAFE_STOP`). Ending `SAFE_STOP`
  costs the service its state either way: the group is formed anew from
  three new replicas. The proxy has no way to tell which of the replicas
  that were left, if any, still held a right state.
- **No `reset from <slot>`.** A reset in `SAFE_STOP` cannot keep the state
  of a replica the operator trusts; it is not provided.
- **If the proxy is killed**, its replicas keep running. Without `-k` a new
  proxy does not use them (it accepts only replicas it started itself), but each set that is
  left costs every slot one start of its budget; stop them by hand.
- **Deadlines are configuration.** A request or resync deadline set too low
  makes a healthy replica look faulty.
- **A proxy that stands still for longer than the request deadline**, because
  it is stopped or the machine gives it no time, may act on the deadline when
  it runs again before it has handled answers that came meanwhile; without
  `-k` it then takes out replicas that had answered. If that leaves fewer than
  two, the group is in `SAFE_STOP`, and the proxy delivers no answer that two
  replicas did not give. No test stops or starves the proxy from outside; S31
  part 10 and S34 make the case with test hooks. One case of this was the
  proxy's own doing and is fixed: with `-k` it writes its record while a
  replica is repaired, and when that write took longer than the deadline,
  replicas that had answered in time were taken out. With `-k` an answer that
  came in time is now counted before the deadline is acted on; without `-k`
  the deadline is acted on as before.
- **No promise of response times.** [TIMING.md](TIMING.md) has what was
  measured of the proxy's own times, on QEMU under WSL, which is not
  representative of hardware.

## AI-assisted development

This project is developed with AI assistance: code and documentation are
written with Claude (Anthropic) through Claude Code, and the commits it
contributed to carry a `Co-Authored-By` line.

## Licence

MIT; see [LICENSE](LICENSE). The repository holds this project's own sources
and scripts only. The QNX SDP, its headers, libraries and images are not in
it; the quick start says how to obtain them under QNX's own licence.
