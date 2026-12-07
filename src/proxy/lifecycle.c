/*
 * tmr_proxy replica lifecycle. PLAN.md sections 2.6 and 3.1 (steps R0 to R2; R3 to R7 are resync.c).
 *
 * Each slot goes round the state machine of src/core/fsm.c:
 *
 *   DOWN -> RESTARTING -> RESYNCING -> HEALTHY -> FAULTY -> DOWN -> ...
 *
 * and a slot whose starts keep failing ends FAILED. This file turns what
 * happens (a worker's report, a death, a deadline, a verdict of the vote)
 * into events for that machine and carries out what it asks for: order a new
 * generation from the worker, kill a process, retire a generation.
 *
 * FAULTY becomes DOWN only when two things have both happened: the process
 * is confirmed dead and collected, and the worker has reported that it has
 * let go of the generation (no job left, connection detached). Only then is
 * the next generation ordered, so two generations of one slot never overlap.
 *
 * Whether a DOWN slot is started again is policy, decided in
 * lifecycle_maintain(): always while the group is forming; afterwards for a
 * service that can be given the state (-r resync, the default, and every
 * replica answered PING), or one declared to have none (-r stateless); never
 * in SAFE_STOP.
 *
 * A replica that has connected is RESYNCING. While the group forms, and for
 * a stateless service, that is passed through at once: there is no state to
 * give it. Otherwise it stays RESYNCING until resync.c has copied the state
 * of the two others into it and promotes it, or gives it up.
 *
 * The restart budget is given back by a replica that has agreed with the
 * decided answer of a request (lifecycle_proved), not by a promotion.
 *
 * Crash detection (design decision D8): the proxy asks for one pulse for
 * PROCMGR_EVENT_PROCESS_DEATH with procmgr_event_notify(). The voter does not
 * take that pulse to name one of its replicas: on each one it asks, with
 * waitpid(WNOHANG), whether any of its own replicas has ended. That is how the
 * proxy looks for a replica that dies while no request is in flight, without a
 * thread waiting in waitpid().
 *
 * Everything here runs in the voter thread.
 */
#include "proxy.h"

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/procmgr.h>
#include <sys/wait.h>

void lifecycle_init(void)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        lc_init(&g.replica[i].lc, g.restart_budget);
    }
}

void lifecycle_watch_deaths(void)
{
    struct sigevent ev;

    /*
     * Our code registers the event with MsgRegisterEvent() against SYSMGR_COID
     * before it asks for the notification.
     */
    SIGEV_PULSE_INIT(&ev, g.self_coid, (short)g.supervisor_prio, TMR_PULSE_PROC_DEATH, 0);
    SIGEV_MAKE_UPDATEABLE(&ev); /* the voter does not read the value: it looks at every slot */
    if (MsgRegisterEvent(&ev, SYSMGR_COID) == -1) {
        tmr_fatal("MsgRegisterEvent for the process-death pulse: %s", strerror(errno));
    }
    if (procmgr_event_notify(PROCMGR_EVENT_PROCESS_DEATH, &ev) == -1) {
        tmr_fatal("procmgr_event_notify(PROCMGR_EVENT_PROCESS_DEATH): %s", strerror(errno));
    }
}

unsigned lifecycle_voting(void)
{
    unsigned n = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        if (lc_votes(g.replica[i].lc.state)) {
            n++;
        }
    }
    return n;
}

/* One step of the slot's state machine. An event the machine refuses here is a bug in the proxy. */
static lc_step_t step(replica_t *rp, lc_event_t ev)
{
    lc_step_t s = lc_step(&rp->lc, ev);

    if (!s.valid) {
        tmr_fatal("lifecycle: slot=%d event %s cannot happen in state %s", rp->slot, lc_event_name(ev),
                  lc_state_name(rp->lc.state));
    }
    return s;
}

/* Learns the pid of the current generation, once its worker has spawned it. */
static void learn_pid(replica_t *rp)
{
    if (rp->pid > 0) {
        return;
    }
    (void)pthread_mutex_lock(&rp->mtx);
    if (rp->spawned_gen == rp->gen) {
        rp->pid = rp->spawned_pid;
    }
    (void)pthread_mutex_unlock(&rp->mtx);
}

/* Carries out LC_ACT_KILL: the process must go, and the worker must let go of the generation. */
static void kill_and_retire(replica_t *rp)
{
    if (rp->pid > 0 && !rp->reaped) {
        /* It may be alive and wrong, alive and stuck, or stopped: our code sends SIGKILL in every case. */
        (void)kill(rp->pid, SIGKILL);
    }
    (void)pthread_mutex_lock(&rp->mtx);
    rp->retire_gen = rp->gen;
    (void)pthread_cond_signal(&rp->cv);
    (void)pthread_mutex_unlock(&rp->mtx);
}

/* FAULTY -> DOWN, once the process is collected and the worker has let go. */
static void try_gone(replica_t *rp)
{
    if (rp->lc.state != LC_FAULTY || !rp->worker_idle || (rp->pid > 0 && !rp->reaped)) {
        return;
    }
    /* pid == 0 here means the process was never spawned; the worker has finished, so that is final. */
    (void)step(rp, LC_EV_GONE);
    keep_note_pid(rp->slot, rp->gen, 0);
    tmr_log("replica slot=%d gen=%u pid=%d name=%s state=DOWN", rp->slot, (unsigned)rp->gen, (int)rp->pid,
            rp->name);
}

/* A start that ended before the replica was promoted. */
static void start_failed(replica_t *rp, const char *why)
{
    (void)step(rp, LC_EV_FAULT);
    rp->start_deadline_ns = 0;
    g.stats.starts_failed++;
    resync_replica_lost(rp->slot, why); /* if it was being resynced, that is over */
    keep_replica_lost(rp->slot);        /* and so is a take-over's install into it */
    tmr_warn("start failed: slot=%d gen=%u pid=%d kind=%s attempt=%u of %u state=FAULTY", rp->slot,
             (unsigned)rp->gen, (int)rp->pid, why, rp->lc.attempts, rp->lc.budget);
    kill_and_retire(rp);
    try_gone(rp);
}

/* Collects the replica's process if it has ended. Returns true if it was collected now. */
static bool reap(replica_t *rp)
{
    int status = 0;

    learn_pid(rp);
    if (rp->pid <= 0 || rp->reaped || waitpid(rp->pid, &status, WNOHANG) != rp->pid) {
        return false;
    }
    rp->reaped = true;
    if (WIFSIGNALED(status)) {
        tmr_log("replica slot=%d pid=%d ended by signal %d", rp->slot, (int)rp->pid, WTERMSIG(status));
    } else {
        tmr_log("replica slot=%d pid=%d exited with status %d", rp->slot, (int)rp->pid, WEXITSTATUS(status));
    }
    return true;
}

/*
 * A replica's process has just been collected. If it was still starting,
 * that start has failed. If the proxy had killed it, this may be the last
 * thing its slot was waiting for. If it was voting, the caller must act:
 * returns true.
 */
static bool after_death(replica_t *rp)
{
    switch (rp->lc.state) {
    case LC_RESTARTING:
    case LC_RESYNCING:
        start_failed(rp, "died");
        return false;
    case LC_HEALTHY:
    case LC_SUSPECT:
        return true;
    default:
        try_gone(rp);
        return false;
    }
}

/*
 * Collects every replica process that has ended. Returns the slots that
 * were in the voting set when they died: those are faults the voter must
 * feed into the open votes. Everything else is dealt with here.
 */
unsigned lifecycle_reap(void)
{
    unsigned died_voting = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if (reap(rp) && after_death(rp)) {
            died_voting |= 1u << i;
        }
    }
    return died_voting;
}

void lifecycle_suspect(int slot)
{
    (void)step(&g.replica[slot], LC_EV_SUSPECT);
}

void lifecycle_cleared(int slot)
{
    (void)step(&g.replica[slot], LC_EV_CLEARED);
}

/* Step R0 and R1: takes a faulty replica out of the voting set and makes sure its process goes. */
void lifecycle_take_out(int slot, fault_route_t route, const char *why, uint64_t seq)
{
    replica_t *rp = &g.replica[slot];
    bool masked;

    (void)step(rp, LC_EV_FAULT);
    if (g.serving && lifecycle_voting() < 2) {
        /* Fewer than two are left to agree: no answer can be voted. Refuse from now on (D10). */
        if (!g.safe_stop) {
            keep_latch("fewer_than_two"); /* -k: in the record before any request is refused for it */
        }
        g.safe_stop = true;
    }
    keep_owners(); /* -k: who holds the state, in the record before the next request is decided */
    if (route == FAULT_OPERATOR) {
        /* Not a fault, and not counted as one: the operator wants this replica replaced, or the whole group. */
        if (g.reforming) {
            tmr_log("operator: reset: slot=%d gen=%u pid=%d stopped, and its state given up state=FAULTY", slot,
                    (unsigned)rp->gen, (int)rp->pid);
        } else {
            g.stats.operator_restarts++;
            tmr_log("operator: slot=%d gen=%u pid=%d taken out to be replaced state=FAULTY mode=%s", slot,
                    (unsigned)rp->gen, (int)rp->pid, tmr_mode_name(voter_mode()));
        }
        kill_and_retire(rp);
        try_gone(rp);
        resync_donor_lost(slot);
        return;
    }
    masked = !g.safe_stop;
    g.stats.faults_detected++;
    if (masked) {
        g.stats.faults_masked++;
    }
    switch (route) {
    case FAULT_CRASH:
        g.stats.detect_crash++;
        break;
    case FAULT_TIMEOUT:
        g.stats.detect_timeout++;
        break;
    case FAULT_MISMATCH:
        g.stats.detect_mismatch++;
        break;
    case FAULT_SCRUB:
        g.stats.detect_scrub++;
        break;
    case FAULT_OPERATOR:
        break;
    }
    tmr_warn("fault: slot=%d gen=%u pid=%d kind=%s seq=%llu state=FAULTY masked=%s mode=%s", slot,
             (unsigned)rp->gen, (int)rp->pid, why, (unsigned long long)seq, masked ? "yes" : "no",
             tmr_mode_name(voter_mode()));
    kill_and_retire(rp);
    try_gone(rp);
    resync_donor_lost(slot); /* a resync that was copying from this replica cannot go on; a scrub goes on without it */
}

void lifecycle_fail_start(int slot, const char *why)
{
    replica_t *rp = &g.replica[slot];

    if (rp->lc.state != LC_RESTARTING && rp->lc.state != LC_RESYNCING) {
        return;
    }
    learn_pid(rp);
    start_failed(rp, why);
}

/* Step R7, or at once where there is no state to copy: the replica joins the voting set. */
void lifecycle_promote(int slot)
{
    replica_t *rp = &g.replica[slot];

    (void)step(rp, LC_EV_RESYNC_OK);
    if (g.serving && !g.reforming) {
        g.stats.restarts++; /* a replica has come back; while the group forms, or forms anew, it is only a later try */
    }
    if (g.serving) {
        keep_owners();
    }
    tmr_log("replica slot=%d gen=%u pid=%d name=%s state=HEALTHY", slot, (unsigned)rp->gen, (int)rp->pid, rp->name);
}

/* The slot's replica gave the answer that was decided for a request: its restart budget is whole again. */
void lifecycle_proved(int slot)
{
    replica_t *rp = &g.replica[slot];

    if (rp->lc.state == LC_HEALTHY && rp->lc.attempts > 0) {
        (void)step(rp, LC_EV_PROVED);
    }
}

/* Step R2, the voter's half: orders a new generation from the slot's worker, if the budget allows one. */
static void start(replica_t *rp)
{
    lc_step_t s = step(rp, LC_EV_START);

    if ((s.actions & LC_ACT_GAVE_UP) != 0) {
        g.stats.replicas_failed++;
        tmr_warn("failed: slot=%d gen=%u gave up after %u starts in a row without a right answer state=FAILED mode=%s",
                 rp->slot, (unsigned)rp->gen, rp->lc.attempts, tmr_mode_name(voter_mode()));
        return;
    }
    rp->gen++;
    keep_note_start(rp->slot, rp->gen); /* -k: in the record before the process can exist */
    rp->pid = 0;
    rp->reaped = false;
    rp->worker_idle = false;
    rp->start_deadline_ns = deadline_now() + (uint64_t)g.start_ms * 1000000u;
    rp->starts++;
    g.stats.starts++;
    tmr_replica_name(rp->name, sizeof rp->name, rp->slot, rp->gen);
    /* rp->program is written by this thread alone, so it can be read here without the slot's mutex. */
    tmr_log("starting: slot=%d gen=%u name=%s attempt=%u of %u state=RESTARTING%s%s", rp->slot, (unsigned)rp->gen,
            rp->name, rp->lc.attempts, rp->lc.budget, rp->program[0] != '\0' ? " program=" : "", rp->program);
    (void)pthread_mutex_lock(&rp->mtx);
    rp->want_gen = rp->gen;
    (void)pthread_cond_signal(&rp->cv);
    (void)pthread_mutex_unlock(&rp->mtx);
}

/*
 * A worker reports on the generation it was ordered to start, or to let go
 * of. Returns the slot's bit if its replica turns out to have died while in
 * the voting set, as lifecycle_reap() does; otherwise 0.
 */
unsigned lifecycle_on_worker(int code, long value)
{
    int slot = tmr_pack_slot(value);
    replica_t *rp;
    unsigned died_voting = 0;

    if (slot < 0 || slot >= TMR_SLOTS || tmr_pack_gen(value) != (g.replica[slot].gen & 0xFFFFu)) {
        tmr_log("ignored a worker pulse for a generation that is not current (slot=%d gen=%u)", slot,
                (unsigned)tmr_pack_gen(value));
        return 0;
    }
    rp = &g.replica[slot];
    learn_pid(rp);

    switch (code) {
    case TMR_PULSE_SPAWNED:
        /* Nothing more than the pid, which is known now. If the process is dead already, it is found below. */
        if (rp->pid > 0) {
            keep_note_pid(slot, rp->gen, rp->pid);
        }
        break;
    case TMR_PULSE_CONNECTED:
        if (rp->lc.state != LC_RESTARTING) {
            break; /* given up on in the meantime; the worker has been told to let go */
        }
        (void)step(rp, LC_EV_CONNECTED);
        rp->start_deadline_ns = 0;
        rp->ping = (int)tmr_pack_seq(value);
        if (keep_installing()) {
            /* -k, a take-over: the replica is not promoted by connecting. It is given the state first (keep.c). */
            if (rp->ping != TMR_PING_CONTRACT) {
                start_failed(rp, "no_contract");
            } else {
                tmr_log("replica slot=%d gen=%u pid=%d name=%s state=RESYNCING", slot, (unsigned)rp->gen, (int)rp->pid,
                        rp->name);
                keep_connected(slot);
            }
        } else if (!g.serving || g.reforming || g.restart != RESTART_RESYNC) {
            /* Nothing to copy: nobody has state yet, or the service is declared to have none. */
            lifecycle_promote(slot);
        } else if (rp->ping != TMR_PING_CONTRACT) {
            /* The group's first replicas could give and take their state; this one cannot be given it. */
            start_failed(rp, "no_contract");
        } else {
            tmr_log("replica slot=%d gen=%u pid=%d name=%s state=RESYNCING", slot, (unsigned)rp->gen, (int)rp->pid,
                    rp->name);
        }
        break;
    case TMR_PULSE_START_FAILED:
        if (rp->lc.state == LC_RESTARTING) {
            start_failed(rp, rp->pid > 0 ? "no_connection" : "spawn_error");
        }
        break;
    case TMR_PULSE_WORKER_IDLE:
        rp->worker_idle = true;
        break;
    default:
        break;
    }

    if (rp->lc.state == LC_FAULTY && rp->pid > 0 && !rp->reaped) {
        /* Condemned before its pid was known: the kill could not be sent then. */
        (void)kill(rp->pid, SIGKILL);
    }
    /*
     * A process that died before its pid was known got no look when its
     * death pulse came, so look now. It may even have connected first and be
     * in the voting set already; then the voter must be told.
     */
    if (reap(rp) && after_death(rp)) {
        died_voting = 1u << slot;
    }
    try_gone(rp);
    return died_voting;
}

/* Start deadlines (PLAN 2.5): a replica that is not connected in time is faulty. */
void lifecycle_deadline(uint64_t now)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if (rp->lc.state == LC_RESTARTING && rp->start_deadline_ns != 0 && now >= rp->start_deadline_ns) {
            learn_pid(rp);
            start_failed(rp, "start_timeout");
        }
    }
}

uint64_t lifecycle_next_deadline(void)
{
    uint64_t earliest = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        const replica_t *rp = &g.replica[i];

        if (rp->lc.state == LC_RESTARTING && rp->start_deadline_ns != 0
            && (earliest == 0 || rp->start_deadline_ns < earliest)) {
            earliest = rp->start_deadline_ns;
        }
    }
    return earliest;
}

/*
 * The group is about to serve. Under the "resync" policy, settle whether a
 * replica can be restarted at all: only if every one of the three answered
 * PING. If one did not, the service does not give and take its state, and a
 * fresh replica of it would answer differently from the two that kept running.
 * Then nothing is restarted, as with -r off (fail closed).
 */
static void settle_contract(void)
{
    char missing[16] = "";

    if (g.restart != RESTART_RESYNC) {
        g.contract = CONTRACT_NOT_ASKED;
        return;
    }
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (g.replica[i].ping != TMR_PING_CONTRACT) {
            size_t n = strlen(missing);

            snprintf(missing + n, sizeof missing - n, " %d", i);
        }
    }
    if (missing[0] == '\0') {
        g.contract = CONTRACT_YES;
        tmr_log("state contract: all three replicas answered PING; a replica that is taken out is restarted and "
                "given the state of the other two");
    } else {
        g.contract = CONTRACT_NO;
        tmr_warn("state contract: PING was not answered as tmr/protocol.h says by slot(s)%s; the state cannot be "
                 "copied, so a replica that is taken out will stay out",
                 missing);
    }
}

/*
 * Brings the group towards what it should be. Called by the voter after
 * every event, so the policy is in one place:
 *   - while the group is forming, every slot is started, again if need be;
 *     when all three are healthy the service name is attached. A slot that
 *     uses up its budget before that ends the proxy: the group cannot form.
 *   - afterwards a DOWN slot is started again if the new replica can be
 *     made equal to the two others: the service gives and takes its state
 *     (-r resync and every replica answered PING), or it is declared to
 *     have none (-r stateless). Not in SAFE_STOP, which only an operator
 *     ends; a replica that was on its way up when SAFE_STOP came, and would
 *     need the state, is stopped.
 */
void lifecycle_maintain(void)
{
    bool may_start = !g.serving || g.reforming
                     || (!g.safe_stop
                         && (g.restart == RESTART_STATELESS
                             || (g.restart == RESTART_RESYNC && g.contract == CONTRACT_YES)));
    bool pending = false;

    if (keep_latched()) {
        /*
         * -k: the record said SAFE_STOP when this proxy started, or the proxy could not find two replicas
         * that agree. It serves, so that its clients are refused and not left waiting, and starts nothing
         * until the operator's reset.
         */
        may_start = g.reforming;
        if (!g.serving) {
            g.safe_stop = true;
            tmr_serve();
        }
    }
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if (g.serving && g.safe_stop && !g.reforming && g.restart == RESTART_RESYNC
            && (rp->lc.state == LC_RESTARTING || rp->lc.state == LC_RESYNCING)) {
            lifecycle_fail_start(i, "safe_stop");
        }
        if (rp->reset_pending && rp->lc.state == LC_DOWN) {
            /* The group is formed anew: this slot begins again, as at the proxy's start, with its budget unused. */
            lc_init(&rp->lc, g.restart_budget);
            rp->reset_pending = false;
        }
        pending = pending || rp->reset_pending;
        /* Not while a scrub is going on: a new replica must not be waiting for its state when the scrub
         * ends, or a state copy would follow the scrub with intake closed all the while (resync.c). */
        if (rp->lc.state == LC_DOWN && may_start && !resync_scrubbing()) {
            start(rp);
        }
        if (rp->lc.state == LC_FAILED && !g.serving) {
            tmr_fatal("replica slot=%d did not start in %u attempts; the group cannot form", i, rp->lc.budget);
        }
        if (rp->lc.state == LC_FAILED && g.reforming) {
            /* The same while the group forms anew, except that the proxy stays: its clients go on being refused. */
            g.reforming = false;
            tmr_warn("operator: reset failed: slot=%d did not start in %u attempts; the group stays in SAFE_STOP", i,
                     rp->lc.budget);
        }
    }
    if (!g.serving && lifecycle_voting() == TMR_SLOTS) {
        settle_contract();
        if (keep_on() && g.contract != CONTRACT_YES) {
            tmr_fatal("-k needs a service that gives and takes its state (libtmr_replica): there is nothing to take over");
        }
        keep_gate(); /* -k: the record is committed, and after a take-over the old replicas are stopped */
        tmr_serve();
    }
    if (g.reforming && !pending && lifecycle_voting() == TMR_SLOTS) {
        /* Three new replicas, each with the service's initial state. The group serves again. */
        settle_contract();
        g.reforming = false;
        g.safe_stop = false;
        keep_reformed(); /* -k: the latch is ended in the record */
        resync_scrub_restart();
        tmr_log("operator: reset completed: three new replicas, generations %u %u %u, mode=%s; the service begins "
                "from its initial state", (unsigned)g.replica[0].gen, (unsigned)g.replica[1].gen,
                (unsigned)g.replica[2].gen, tmr_mode_name(voter_mode()));
    }
}

/*
 * The operator's "reset" for a group in SAFE_STOP (PLAN 2.6, 2.8). Fewer
 * than two replicas could be trusted, and that has not changed: whatever
 * is still running is stopped, and three new replicas are started as when
 * the proxy starts, each with the service's initial state. The state the
 * service had is given up. Until all three are healthy the group stays in
 * SAFE_STOP and goes on refusing; the service name and the clients'
 * connections stay as they are.
 *
 * The voter has noted the replicas that are still in the voting set, and
 * takes them out after this call as it takes out a faulty one, so that a
 * request that still waits for one of them is closed (voter.c). What is
 * stopped here is a replica that was on its way up.
 */
void lifecycle_reform(void)
{
    g.reforming = true;
    g.stats.group_resets++;
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        rp->reset_pending = true;
        switch (rp->lc.state) {
        case LC_RESTARTING:
        case LC_RESYNCING:
            learn_pid(rp);
            (void)step(rp, LC_EV_FAULT);
            rp->start_deadline_ns = 0;
            resync_replica_lost(i, "operator_reset");
            tmr_log("operator: reset: slot=%d gen=%u pid=%d stopped while it was starting state=FAULTY", i,
                    (unsigned)rp->gen, (int)rp->pid);
            kill_and_retire(rp);
            try_gone(rp);
            break;
        case LC_FAILED:
            (void)step(rp, LC_EV_RESET);
            break;
        default:
            break; /* HEALTHY, SUSPECT: the voter takes it out. FAULTY: on its way down. DOWN: nothing to stop */
        }
    }
}

/* The operator's reset of a slot that was given up: it may be started again, with its budget unused. */
unsigned lifecycle_reset_failed(int slot)
{
    unsigned n = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if ((slot < 0 || slot == i) && rp->lc.state == LC_FAILED) {
            (void)step(rp, LC_EV_RESET);
            tmr_log("operator: slot=%d was FAILED and may be started again state=DOWN", i);
            n++;
        }
    }
    return n;
}
