# Planted defects (mutations)

Each patch here puts one defect into the code. A test suite is only worth what it notices, so each defect has a test that is aimed at it, and that test must fail when the defect is there.

```bash
make mutation-test
```

does that for every patch in turn (`scripts/run_mutation_tests.sh`):

1. It runs the tests that are aimed at the defects on the unchanged code. They must pass.
2. For each patch it copies the tree into a temporary directory, applies the patch to the copy, builds, deploys to the VM and runs the tests named for that patch. They must fail. The working tree itself is never patched, so a defect cannot be committed by accident.
3. It builds and deploys the unchanged code again.

The run fails if any defect survives. It also fails if a patch no longer applies, if the code with the patch does not build, if a test does not finish, or if a patch and the list do not match one to one. `scripts/run_mutation_tests.sh d04-crosscheck-prefix-only` runs one patch. The transcript is `reports/mutation-tests-<date>.txt`.

## The files

- `MANIFEST` is the list the script reads: for each patch, the tests aimed at it, options for those tests (for example `S14_ONLY=longget0,longget2`, which makes S14 run only those cases), a line the output must contain where that matters, and what the defect is.
- `dNN-*.patch` are the defects, and `rNN-*.patch` the ones the review of 13.13 planted.
- `make-patches.py` holds each defect once more, as a list of replacements, and writes the patches again from the code as it is now. Run it when `make mutation-test` says a patch DOES NOT APPLY. If a replacement no longer finds its text, the script stops and names it; then the code the defect was aimed at has changed and a person has to look.

## The defects

D1 to D13 were planted during the review of stage 4 on 24 November 2026. The whole suite of that day was run against each. Four were noticed by no test (D4 to D7), one made a test wait for ever (D10), and two were noticed only by the way (D12, D13). The column "then" says what the suite of the review did; "aimed at it now" is the test, and the cases of it, that `make mutation-test` runs.

| Patch | Defect | Then | Aimed at it now |
|---|---|---|---|
| `d01-crosscheck-skipped` | GET_STATE goes to the first healthy replica only; its state is installed without the cross-check | S6, S14, S16 | S14: a wrong snapshot from either healthy replica (`badget`, `badget0`) |
| `d02-verify-no-compare` | The check after install does not compare length or bytes | S14 | S14: the new replica keeps a wrong state (`badset`) |
| `d03-admit-one-in-snapshot` | One client request is taken during the snapshot | S3, S4, S5, S12, S14, S15 | S15: the proxy's count of received messages must not move from the cut to the promotion |
| `d04-crosscheck-prefix-only` | The cross-check compares only the bytes both snapshots have, not their lengths | not caught | S14: one healthy replica gives a state one byte longer (`longget0`, `longget2`) |
| `d05-verify-ignores-length` | The check after install ignores the length | not caught | S14: the new replica keeps the state with a byte added (`longset`) |
| `d06-no-zero-fill` | The state buffer is not zeroed before a control message | not caught | S14: an answer to GET_STATE that announces a state and carries none (`thin`) |
| `d07-deadline-from-cut` | The deadline of the copy runs from the cut, so a drain is charged to the two healthy replicas | see below | S14: a drain that outlasts the resync deadline (`slowdrain`) |
| `d08-limit-off-by-one` | A state of exactly 65,536 bytes is refused | S12 | S12 part 2: nine resyncs with a state of 65,536 bytes |
| `d09-failed-resync-free` | A resync that is given up does not count against the restart budget | S14, S16 | S14 part 3: every new generation fails its resync (`always`, `differ`) |
| `d10-late-donor-kept` | A healthy replica that misses the resync deadline is kept; only the new replica is given up | S6, which then waited for ever | S6. The output must also show the proxy ending itself: `fatal: no request has been taken for ...` |
| `d11-empty-state-refused` | A state of 0 bytes is refused | not run | S14 part 5: a service with an empty state (`empty`) |
| `d12-no-drain` | No drain: the snapshot is asked for at the cut | S14 and S15, by the step's name only | S14 `slowdrain`: without the drain both healthy replicas are taken for late and the group ends in SAFE_STOP |
| `d13-lib-short-read` | `libtmr_replica` accepts a SET_STATE shorter than its header says | S17, through the counter's own length rule | S17 part 2: a short SET_STATE to a service whose state has the announced length |
| `d14-any-local-sender` | `libtmr_replica` answers every local process, not only its proxy | new | S19 |
| `d15-resync-never-verified` | The check after install always fails, so no resync is ever completed | new | S18: the run must complete resyncs, not only survive |
| `d17-guard-counts-idle` | The intake guard counts time with intake open as well, so a group that is only idle is ended | new | S21: an idle group, a slow start and SAFE_STOP, each longer than the guard's limit |
| `d16-bare-takes-any-ctl` | A bare service (`any_sender`) takes control messages from every sender, not only from its parent | new | S19 part 4: control messages sent to a bare service by a process that did not start it |
| `d18-scrub-no-compare` | The scrub does not compare the digests | new | S23 part 1: a flipped bit that no answer shows |
| `d19-scrub-no-drain` | No drain before the digests: a scrub is charged for a client's slow request | new | S23 part 3: a request longer than the resync deadline with a scrub due |
| `d20-scrub-blames-majority` | The scrub takes out one of the two replicas that agree, not the one that differs | new | S23 part 1: the replica that held the wrong total must be the one that goes |
| `d21-scrub-intake-open` | Requests are taken while a scrub is going on | new | S23 part 7: while the digests are out, the request of a client that sends must not be taken |
| `d22-scrub-late-replica-kept` | A replica that does not give its digest by the deadline is kept | new | S23 part 4. The output must also show the proxy ending itself: `fatal: no request has been taken for ...` |
| `d23-ctl-restart-in-duplex` | `restart <slot>` takes a healthy replica out of a group that has only two | new | S24 part 4: with one slot FAILED, a restart of a healthy replica must be refused and change nothing |
| `d24-ctl-reset-keeps-survivor` | `reset` in SAFE_STOP keeps the replica that was left, with the state it has, beside two new ones | new | S24 part 5: after a reset every slot has a new process and the old one is gone |
| `d25-ctl-program-every-slot` | `program <slot> <path>` sets the program for all three slots, not for the one that was named | new | S24 part 7a: the status device names the program for slot 1 and for no other, and slot 0, restarted afterwards, still runs the command line's program |
| `d26-ctl-program-any-state` | `program <slot> <path>` is taken whatever state the group is in, also where `restart` of that slot would be refused | new | S24 part 7d: while the group forms, under `-r off`, in DUPLEX, for a slot that is DOWN and in SAFE_STOP the command must be refused, and the slot's next replica must be of the old program |
| `d27-ctl-owned-by-service-user` | The `ctl` file is left to the proxy's own user, which is the replicas' user too | new | S27 part 2: the service's own user must not be able to write a command |
| `d28-ability-too-many` | The proxy keeps an ability it does not need, FORK (until 6.14 it was PRIORITY, which our policy does not give the proxy's type; FORK, which it does give, replaced it) | new | S27 part 1: the proxy's abilities, read with `pidin`, must be the five and no other |
| `d29-root-group-kept` | Root's groups are kept when the user is taken (`setgroups()` is skipped) | new | S27 part 1: the proxy's only group must be the service's |
| `d30-service-keeps-what-it-has` | `counter_svc` does not call `tmr_drop_root()` | new | S27 parts 1 and 4: a replica's abilities must be PUBLIC_CHANNEL and no other |
| `d31-missing-ability-not-fatal` | The proxy goes on without its status and `ctl` files when it cannot attach them | new | S27 part 5: without PATHSPACE the proxy must end before it starts a replica |
| `d32-client-keeps-root` | `lander_sim` does not call `tmr_client_not_root()` and stays the user that started it | new | S27 part 7: the client's ids must be the clients' user throughout, and its abilities none |
| `d33-policy-type-not-taken` | With a security policy in force the proxy does not take its type | new | S28 part 1: the proxy's type must be `tmr_proxy_t` and each replica's `tmr_replica_t` |
| `d34-policy-type-failure-not-fatal` | A proxy that cannot take the policy's type serves without it | new | S28 part 5: started as a user that is not root without the type, the proxy must end before it serves |
| `d35-pump-goes-on-without-an-answer` | `pump_sim` raises no alarm when the dose service does not answer | new | S29 part 2: with the proxy killed the pump must stop with its alarm and end |
| `d36-lander-takes-no-answer-for-an-answer` | `lander_sim` does not fall back when guidance does not answer | new | S29 part 1: with the proxy killed the lander must fly by the backup law from the next tick |
| `d37-takeover-digests-not-compared` | The take-over takes the first two survivors that answer, whatever their digests are | new | S30 part 2: with one survivor's state corrupted, the two that agree must be the ones taken, and the total kept |
| `d38-takeover-survivors-stopped-early` | The old replicas are stopped at the verdict, not after the commit | new | S31 part 1: a proxy that dies when its new replicas are started or given the state must leave the three old ones running |
| `d39-takeover-committed-before-the-check` | The record says SERVING before the new replicas have been given the state and checked | new | S31 part 1: at those two steps the record must say TAKEOVER |
| `d40-latch-not-written` | SAFE_STOP is not written to the record | new | S31 parts 3 and 4: the record must say SAFE_STOP, and the proxy that is started next must begin in it |
| `d41-starts-not-counted` | The starts of the proxy are not counted | new | S31 part 5: the start after the fifth kill without a decided request must begin in SAFE_STOP |
| `d42-window-stays-four` | With `-k` a second request is taken while a replica has not answered the first | new | S30 part 9: with one replica frozen, one request is received and no second one |
| `d43-lib-reader-may-set-state` | `libtmr_replica` takes SET_STATE from any process with the proxy's type | new | S32 part 2: such a process, not the parent, must be refused SET_STATE |
| `d44-lib-anybody-may-read` | A replica of a proxy with `-k` answers DIGEST and GET_STATE to whoever reaches it | new | S32 part 2: root without a type must be refused both |
| `d45-record-open-to-the-service-user` | The record can be read and written by everybody | new | S32 part 3: the replicas' user, with and without a type, must not read, write, remove or replace it |
| `d46-survivor-pid-not-compared` | Whoever holds a replica's name is taken for the replica the record names | new | S30 part 6c: two strangers that agree with each other, at two replicas' names, must not be counted |
| `d47-takeover-survivors-taken-to-agree` | The survivors that answered are taken to agree, and the state of the first is taken | new, after the review | S33: the step at the end of a round, with the clients held and a bit flipped in one replica's state. In the round whose slot is 0 the flipped state is taken: the state is not what the clients were told, and a client is given a wrong answer |
| `d48-two-survivors-never-enough` | Fewer than three survivors that answered always mean SAFE_STOP, also two that agree | the review's addendum (its x33) | S33: a proxy that begins in SAFE_STOP must have had two survivors whose digests differ. S30 parts 3 and 7 catch it too |
| `d49-answers-in-time-taken-out-as-late` | At a deadline the voter does not look first at the answers that are already here | the review's second addendum, finding 1 | S31 part 10: every write of the record takes 150 ms longer than the request deadline allows; a replica that is killed must be repaired, and none may be taken out as late |
| `d50-abandon-for-any-error` | A worker's pulse that fails with any error ends the proxy without a latch | the review's second addendum, finding 2 | S31 part 9, second case: the pulse fails with EAGAIN; the proxy must end by the fatal path and leave SAFE_STOP in the record |
| `d51-entry-read-after-the-note` | A worker reads the request's entry for its DONE pulse after its note, when the voter may have given the entry to the next request | the review's third addendum | S31 part 11: two workers held between the note and the pulse past the deadline; the client must be given no wrong answer |
| `d52-deadline-change-without-k` | A proxy without `-k` takes, at a deadline, the answers its workers noted in time, as every proxy did from `007a61a` to `d36225e` | decision 55 | S34 part 1: a worker held past the deadline after its answer, without `-k`; its replica must be taken out as late, as on `main` |
| `d53-long-service-name-taken` | A service name longer than 96 characters is taken | decision 59 (the audit's A3) | S35 part 2: a name of 97 characters is refused before anything starts |
| `d54-replica-name-cut` | A replica's name is built in 96 bytes again, so a long service name loses its suffix and the three slots share one name | decision 59 (the audit's A3) | S35 part 1: a service name of 96 characters forms a group with exact names |
| `r01-takeover-one-survivor-enough` | The take-over takes the state of a single survivor that answered; two that agree are not required | review | S30 part 6: fewer than two that agree must end in SAFE_STOP. Caught (and by the host test `test_takeover`) |
| `r02-install-not-read-back` | A new replica of a take-over is promoted when it accepts SET_STATE; its state is not read back | review | S31 part 2. **Not caught** at the review: the first request's vote takes the bad replica out and a resync replaces it before the test looks (review F1). Caught since `3b2fecd`: the generations and the `installed` lines are checked before any request, and two new replicas that keep the same wrong state must both be replaced |
| `r03-latch-cleared-at-start` | A proxy that finds SAFE_STOP in the record clears it and reads the survivors | review | S31 part 3: the proxy after a latched one must begin in SAFE_STOP and ask no survivor. Caught |
| `r04-intake-before-old-stopped` | After the commit the service name is attached and requests are taken while the old replicas still run | review | S30 part 1: the old replicas must be gone when the name is there. Caught |
| `r05-latch-after-refusal` | A running group that finds no majority refuses first and writes SAFE_STOP after | review | S31 part 4. **Not caught** at the review: its check of the order only looks for the line (review F7). Caught since `3b2fecd`: the proxy is made to die at the instant before its first refusal, and the record must say SAFE_STOP then |
| `r06-bytes-of-first-answer` | The state installed is the bytes of the first survivor that answered, agreeing or not | review | S30 parts 2 and 3. **Not caught** at the review: part 2 corrupts slot 1 only (review F2). Caught since `3b2fecd`: part 2 corrupts each slot in turn |
| `r07-state-not-checked-against-digest` | A survivor's bytes are not checked against the digest it gave | review | S30 parts 2 and 3. **Not caught** at the review: no survivor gives bytes that differ from its digest (review F2). Caught since `3b2fecd`: in part 2 each slot in turn gives the right digest and then bytes with one bit wrong |
| `r08-orderly-stop-ends-takeover` | An orderly stop in the middle of a take-over writes ENDED | review | S31 part 1. **Not caught** at the review: no test stops a proxy in order during a take-over (review F3). Caught since `3b2fecd`: part 1 sends SIGTERM while a new replica hangs in SET_STATE; the record must still say TAKEOVER |
| `r09-unchecked-process-stopped` | A process the record names is sent SIGKILL although it could not be checked | review | S30 parts 3 and 6. **Not caught** at the review: no take-over succeeds while a listed process cannot be checked (review F8). Caught since `3b2fecd` by S30 part 10: a replica that was started and has no name yet when its proxy is killed must still run after the take-over |
| `r10-record-older-copy-wins` | Of the two copies of the record the older one counts | review | S31 part 3: the latch must be seen by the next proxy. Caught (and by the host test `test_record`) |

Notes:

- D7 of the review removed the drain's deadline, and no test noticed. The answer was to take that deadline out: the drain cannot outlast the request deadline of the requests it waits for, and the old deadline blamed the new replica for a client's slow request (finding F7). So that defect cannot be planted any more. `d07-deadline-from-cut` is its opposite, the old behaviour brought back.
- So D7 is caught only as its opposite, and of the twelve defects of the review, eleven are planted as the review planted them and one, D7, as its opposite. The original D7 is not kept as a patch: it would no longer apply, and the runner counts a patch that does not apply as a failure. This was decided on 25 November 2026.
- D11 was planned in the review and dropped, because no test had a state of 0 bytes. Now two have.
- D14 and D15 belong to rules that were added after the review: a replica answers only its proxy (finding F1), and S18 fails unless enough of its rounds complete a resync (finding F3).
- D17 belongs to S21, added on 25 November 2026: the guard of `voter.c` must count only time in which intake is closed.
- D16 belongs to the rule added on 25 November 2026: `any_sender` opens a service's own requests to everybody, and its control messages still only to its parent. D16 is the rule as it was before, under which a bare service took a `SET_STATE` from anyone.
- D18 to D22 belong to the state scrub of stage 6 (PLAN.md 3.5) and to S23. D22 is to the scrub what D10 is to the resync: the answer that never comes is waited for with intake closed, and the guard of `voter.c` ends the proxy.
- D23 and D24 belong to the operator's `ctl` file (PLAN.md 2.8) and to S24. Each makes a command do what the voter must refuse or must not leave undone: D23 ends in SAFE_STOP by the operator's own hand, and D24 forms a group of two new replicas and one that still holds the old state, which the vote then takes for faulty at the first answer that depends on the state.
- D25 and D26 belong to the third command of that file, `program <slot> <path>`, which starts one slot from another program (PLAN.md 14.1 and 6.12) and to S24 part 7. D25 would update all three replicas at the next restart of each, without a trial of one. D26 would let a program be set at a moment when the operator could not also start it, so that the next fault of that slot, and not the operator, decides when the new program first runs.
- D27 to D31 belong to the proxy and its replicas without root (PLAN.md 6.13) and to S27. D27 would let a replica, which runs as the proxy's user, write `reset` or `program` to the group's own `ctl` file. D28 and D29 leave the process more than it needs: an ability, or root's group. D30 is a service that gives up neither root nor the abilities it does not need. D31 is the opposite of failing closed: a proxy that serves without the file its operator needs.
- D32 belongs to the demos' clients, which have a user of their own (PLAN.md 6.14) and to S27 part 7. A client that stays root is not held to the clients' user, which our setup keeps away from the group's `ctl` file and from the proxy.
- D33 and D34 belong to the security policy (PLAN.md 6.14) and to S28. Neither can be seen on a target without the policy, so the mutation test runs S28 for them with `S28_NEED_POLICY=1`, which makes S28 fail there instead of saying that it has nothing to check: `make mutation-test` needs the image `make image` builds. D33 is the proxy without its type, which S28 then finds on neither the proxy nor its replicas; D34 is the fail-open form of the same.
- D35 and D36 are in the demos' clients, not in the proxy, and belong to S29 (PLAN.md 6.15): the proxy is a single point of failure, and what protects the lander and the patient when it dies is the client's own fallback. Each defect takes that fallback away.
- D37 to D46 belong to `tmr_proxy -k`, the proxy that takes the state back after a restart (PLAN.md 13.13), and to S30, S31 and S32. They need the image with the security policy, as D33 and D34 do: without it S30 and S31 fail before they begin, for every defect and for none. D37 and D46 would let a wrong state be taken over. D38 and D39 would lose the only checked copy of the state if the new proxy died too. D40 and D41 undo what makes SAFE_STOP and the limit of the restart loop last. D42 lets the replicas differ by more than the one request the take-over's vote can decide. D43 to D45 are what a process that is not the proxy could do to the state or to the record.
- R01 to R10 were planted by the review of 13.13 on 26 November 2026, each on the spare VM with the tests named for it. Six of them, R02 and R05 to R09, passed those tests when they were planted; tests that catch them were then added to S30 and S31, and since then `make mutation-test` catches all ten (the last run is in `reports/`). R02, R06, R07 and R08 were each caught by a scratch test of the review (S99, on its local branch `review-scratch`) that drives the case S30 and S31 leave out; with R02 a client was given a wrong total. R05 is all but equivalent in what it leads to, and R09 matters only if a process number is given out again. R01 and R10 are also caught by the host tests, which the mutation test does not run.
- D10 needs no handling by hand any more. Every test script has a time limit, and the proxy ends itself when it has taken no request for longer than its deadlines allow.

The results of the last run are in `reports/`.
