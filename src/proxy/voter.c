/*
 * tmr_proxy voter: the main thread. PLAN.md sections 2.3 to 2.7.
 *
 * The voter is the only thread that receives from the proxy's channel and
 * the only one that replies to clients. It gives each client request a
 * sequence number, queues it to every healthy replica's worker, feeds the
 * results into a vote and answers the client the moment two replicas agree.
 *
 * Lazy intake (design decision D6): the voter calls
 * MsgReceive() only when it can start a new request. Otherwise it calls
 * MsgReceivePulse() and takes no client message, so nothing is queued in
 * here.
 *
 * A replica leaves the voting set by one of three routes: its answer differs
 * from the majority, it gives no answer by the request deadline, or it dies
 * (a failed send or the process-death pulse). Each ends in the same place,
 * settle_faults(). What becomes of the replica after that, and how it comes
 * back, is lifecycle.c.
 *
 * Until all three replicas have been healthy once, the service name is not
 * attached and no request is taken. After every event the voter lets
 * lifecycle_maintain() start whatever should be running and
 * resync_maintain() go on with a resync, re-arms the one timer and
 * publishes the state for the status device.
 *
 * While a restarted replica is being given the state (resync.c) intake is
 * closed as well: the voter takes pulses only, and no client message. That
 * is step R3 of PLAN section 3.
 *
 * The voter sends nothing to a replica: it receives, replies, arms a timer
 * and calls kill().
 *
 * One guard stands over all of this (intake_guard): the time for which no
 * request is taken has a limit that follows from the two deadlines. If it
 * passes, the proxy has lost track of something, says so and ends.
 */
#include "proxy.h"

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/iomsg.h>

/* Replicas found faulty and still to be taken out of the group. */
static unsigned condemned;
static char condemned_why[TMR_SLOTS][48];
static uint64_t condemned_seq[TMR_SLOTS];
static fault_route_t condemned_route[TMR_SLOTS];

static bool in(unsigned mask, int slot)
{
    return (mask & (1u << slot)) != 0;
}

static bool in_group(const replica_t *rp)
{
    return lc_votes(rp->lc.state);
}

/* The replicas a new request is sent to. */
static unsigned healthy_mask(void)
{
    unsigned mask = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        if (g.replica[i].lc.state == LC_HEALTHY) {
            mask |= 1u << i;
        }
    }
    return mask;
}

/*
 * STARTING until the name is attached. Then TRIPLEX with three replicas in
 * the voting set and DUPLEX with two. SAFE_STOP once fewer than two were
 * left; that stays, whatever comes back, until an operator reset (PLAN 2.6).
 */
group_mode_t voter_mode(void)
{
    if (!g.serving) {
        return MODE_STARTING;
    }
    if (g.safe_stop) {
        return MODE_SAFE_STOP;
    }
    return lifecycle_voting() == TMR_SLOTS ? MODE_TRIPLEX : MODE_DUPLEX;
}

void voter_print_stats(void)
{
    const stats_t *s = &g.stats;

    tmr_log("stats group=%s mode=%s received=%llu voted=%llu no_majority=%llu refused=%llu rejected=%llu "
            "faults_detected=%llu faults_masked=%llu pulses_dropped=%llu unblock_ignored=%llu "
            "detect_crash=%llu detect_timeout=%llu detect_mismatch=%llu suspects=%llu "
            "starts=%llu restarts=%llu starts_failed=%llu replicas_failed=%llu "
            "resyncs_started=%llu resyncs_completed=%llu resyncs_aborted=%llu snapshot_mismatch=%llu "
            "detect_scrub=%llu scrubs_started=%llu scrubs_completed=%llu scrubs_aborted=%llu scrub_mismatch=%llu "
            "ctl_accepted=%llu ctl_refused=%llu operator_restarts=%llu group_resets=%llu",
            g.service, tmr_mode_name(voter_mode()), (unsigned long long)s->received,
            (unsigned long long)s->voted, (unsigned long long)s->no_majority, (unsigned long long)s->refused,
            (unsigned long long)s->rejected, (unsigned long long)s->faults_detected,
            (unsigned long long)s->faults_masked, (unsigned long long)s->pulses_dropped,
            (unsigned long long)s->unblock_ignored, (unsigned long long)s->detect_crash,
            (unsigned long long)s->detect_timeout, (unsigned long long)s->detect_mismatch,
            (unsigned long long)s->suspects, (unsigned long long)s->starts, (unsigned long long)s->restarts,
            (unsigned long long)s->starts_failed, (unsigned long long)s->replicas_failed,
            (unsigned long long)s->resyncs_started, (unsigned long long)s->resyncs_completed,
            (unsigned long long)s->resyncs_aborted, (unsigned long long)s->snapshot_mismatch,
            (unsigned long long)s->detect_scrub, (unsigned long long)s->scrubs_started,
            (unsigned long long)s->scrubs_completed, (unsigned long long)s->scrubs_aborted,
            (unsigned long long)s->scrub_mismatch, (unsigned long long)s->ctl_accepted,
            (unsigned long long)s->ctl_refused, (unsigned long long)s->operator_restarts,
            (unsigned long long)s->group_resets);
    for (int i = 0; i < TMR_SLOTS; i++) {
        const replica_t *rp = &g.replica[i];

        tmr_log("replica slot=%d gen=%u pid=%d name=%s state=%s", i, (unsigned)rp->gen, (int)rp->pid, rp->name,
                lc_state_name(rp->lc.state));
    }
}

static request_t *free_request(void)
{
    for (int i = 0; i < TMR_WINDOW; i++) {
        if (!g.request[i].in_use) {
            return &g.request[i];
        }
    }
    return NULL;
}

bool voter_idle(void)
{
    for (int i = 0; i < TMR_WINDOW; i++) {
        if (g.request[i].in_use) {
            return false;
        }
    }
    return true;
}

static request_t *find_request(uint64_t seq)
{
    for (int i = 0; i < TMR_WINDOW; i++) {
        if (g.request[i].in_use && g.request[i].seq == seq) {
            return &g.request[i];
        }
    }
    return NULL;
}

/* Notes a replica as faulty. It is taken out by settle_faults(). */
static void condemn(int slot, fault_route_t route, uint64_t seq, const char *why)
{
    if (!in_group(&g.replica[slot]) || in(condemned, slot)) {
        return;
    }
    condemned |= 1u << slot;
    condemned_route[slot] = route;
    condemned_seq[slot] = seq;
    snprintf(condemned_why[slot], sizeof condemned_why[slot], "%s", why);
}

/* For resync.c: a voting replica failed outside a request. The caller's caller settles. */
void voter_condemn(int slot, fault_route_t route, const char *why)
{
    condemn(slot, route, g.next_seq, why);
}

/*
 * Acts on what one step of a vote changed: answers the client if the vote
 * was just decided or just lost its majority, tracks suspects, and notes the
 * replicas found faulty. Taking them out is left to settle_faults(), because
 * that feeds failures into other open votes and would re-enter this function.
 */
static void apply_result(request_t *rq, const vote_result_t *r)
{
    if (r->decided_now) {
        const vote_outcome_t *w = &rq->vote.out[r->winner];

        /* The result is not looked at: a client that is gone by now needs nothing more. */
        if (w->kind == VOTE_OUT_REPLY) {
            (void)MsgReply(rq->rcvid, (long)w->status, w->data, w->len);
        } else {
            (void)MsgError(rq->rcvid, (int)w->status);
        }
        rq->replied = true;
        g.undecided--;
        g.stats.voted++;
        keep_decided();
    } else if (r->no_majority_now) {
        /* Never deliver an answer that two replicas did not produce (D10). */
        keep_latch("no_majority"); /* -k: in the record before the refusal */
        keep_test_refusal();
        (void)MsgError(rq->rcvid, EIO);
        rq->replied = true;
        g.undecided--;
        g.stats.no_majority++;
        tmr_warn("no majority: seq=%llu refused with EIO", (unsigned long long)rq->seq);
    }

    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];
        const vote_outcome_t *o = &rq->vote.out[i];

        if (in(r->suspect_now, i) && rp->lc.state == LC_HEALTHY) {
            lifecycle_suspect(i);
            g.stats.suspects++;
            tmr_warn("suspect: slot=%d gen=%u seq=%llu differs from the only other answer so far", i,
                     (unsigned)rp->gen, (unsigned long long)rq->seq);
        }
        if (in(r->cleared_now, i) && rp->lc.state == LC_SUSPECT) {
            lifecycle_cleared(i);
            tmr_log("cleared: slot=%d gen=%u seq=%llu the third answer agreed with it", i, (unsigned)rp->gen,
                    (unsigned long long)rq->seq);
        }
        if (!in(r->faulty_now, i)) {
            continue;
        }
        if (o->kind != VOTE_OUT_FAIL) {
            condemn(i, FAULT_MISMATCH, rq->seq, rq->vote.decision == VOTE_DECIDED ? "mismatch" : "no_majority");
        } else if (o->status == TMR_FAIL_DEADLINE) {
            condemn(i, FAULT_TIMEOUT, rq->seq, "timeout");
        } else {
            char why[48];

            snprintf(why, sizeof why, "send_error(%s)", strerror(rq->send_errno[i]));
            condemn(i, FAULT_CRASH, rq->seq, why);
        }
    }
}

/*
 * Arms the timer for the earliest deadline there is: among the requests that
 * still wait for a replica, the replicas that are being started, the resync,
 * and the intake guard (0 if intake is open).
 */
static void rearm_deadline(uint64_t guard)
{
    uint64_t earliest = lifecycle_next_deadline();
    uint64_t resync = resync_next_deadline();

    if (resync != 0 && (earliest == 0 || resync < earliest)) {
        earliest = resync;
    }
    if (guard != 0 && (earliest == 0 || guard < earliest)) {
        earliest = guard;
    }

    for (int i = 0; i < TMR_WINDOW; i++) {
        const request_t *rq = &g.request[i];

        if (rq->in_use && rq->vote.reported != rq->vote.expected && (earliest == 0 || rq->deadline_ns < earliest)) {
            earliest = rq->deadline_ns;
        }
    }
    deadline_arm(earliest);
}

/*
 * Takes out every replica noted as faulty, then frees the requests that are
 * finished: answered, vote closed, and released by every worker that was
 * given a job for them.
 */
static void settle_faults(void)
{
    while (condemned != 0) {
        for (int slot = 0; slot < TMR_SLOTS; slot++) {
            if (!in(condemned, slot)) {
                continue;
            }
            condemned &= ~(1u << slot);
            lifecycle_take_out(slot, condemned_route[slot], condemned_why[slot], condemned_seq[slot]);

            /*
             * Its answers to the other open requests will not be used. Give
             * each of those votes a failure for this slot now, so they close.
             */
            for (int i = 0; i < TMR_WINDOW; i++) {
                request_t *rq = &g.request[i];

                if (rq->in_use && in(rq->vote.expected, slot) && !in(rq->vote.reported, slot)) {
                    vote_outcome_t o = { .kind = VOTE_OUT_FAIL, .status = TMR_FAIL_REPLICA_DOWN };
                    vote_result_t r = vote_add(&rq->vote, slot, &o);

                    apply_result(rq, &r);
                }
            }
        }
    }
    for (int i = 0; i < TMR_WINDOW; i++) {
        request_t *rq = &g.request[i];

        if (rq->in_use && rq->replied && rq->vote.reported == rq->vote.expected && rq->released == rq->handed) {
            /*
             * Every answer is in: note which replicas gave the decided one. A
             * replica that did has proved itself, if it is still the generation
             * the request was sent to.
             */
            for (int slot = 0; slot < TMR_SLOTS; slot++) {
                if (rq->vote.verdict[slot] == VOTE_V_AGREED) {
                    g.replica[slot].agreed++;
                    if (rq->gen[slot] == g.replica[slot].gen) {
                        lifecycle_proved(slot);
                    }
                }
            }
            rq->in_use = false;
        }
    }
}

/* A worker has finished with one job. */
/*
 * Answers the voter took at a deadline, before their DONE pulses (on_deadline). The pulse of each is still
 * on its way and must not be taken for one that matches nothing. At most one per slot and open request.
 * With -k only (decision 55): without -k no answer is taken early and this stays empty.
 */
static uint64_t taken_early[TMR_SLOTS][TMR_WINDOW];

/* A worker has the answer of slot's replica to this request: the job is released and the answer voted on. */
static void take_done(request_t *rq, int slot, unsigned gen16)
{
    replica_t *rp;

    rq->released |= 1u << slot;
    keep_test_released(rq->seq, rq->handed, rq->released);
    rp = &g.replica[slot];

    /* The result counts only if the replica is still in the group and this vote still waits for it. */
    if (in_group(rp) && gen16 == (rp->gen & 0xFFFFu) && !in(rq->vote.reported, slot)) {
        vote_outcome_t o = { .kind = VOTE_OUT_NONE };
        vote_result_t r;
        long rc;
        int err;
        bool dead;

        (void)pthread_mutex_lock(&rp->mtx);
        rc = rq->send_rc[slot];
        err = rq->send_errno[slot];
        dead = rq->send_dead[slot];
        (void)pthread_mutex_unlock(&rp->mtx);

        if (rc != -1) {
            o = (vote_outcome_t){ VOTE_OUT_REPLY, rc, rq->reply[slot], rq->reply_len };
        } else if (dead) {
            o = (vote_outcome_t){ VOTE_OUT_FAIL, TMR_FAIL_SEND, NULL, 0 };
        } else {
            o = (vote_outcome_t){ VOTE_OUT_ERROR, err, NULL, 0 };
        }
        r = vote_add(&rq->vote, slot, &o);
        apply_result(rq, &r);
    }
}

static void on_done(long value)
{
    int slot = tmr_pack_slot(value);
    uint64_t seq = tmr_pack_seq(value);
    request_t *rq = find_request(seq);

    if (keep_on() && slot >= 0 && slot < TMR_SLOTS) { /* -k only (decision 55) */
        for (int i = 0; i < TMR_WINDOW; i++) {
            if (taken_early[slot][i] == seq && seq != 0) {
                taken_early[slot][i] = 0; /* this answer was taken at a deadline; its pulse has nothing more to say */
                return;
            }
        }
    }
    if (slot < 0 || slot >= TMR_SLOTS || rq == NULL || !in(rq->handed, slot) || in(rq->released, slot)) {
        tmr_log("ignored a DONE pulse that matches no open job (slot=%d seq=%llu)", slot, (unsigned long long)seq);
        return;
    }
    take_done(rq, slot, tmr_pack_gen(value));
    settle_faults();
}

/*
 * Before a deadline is acted on: the answers that are already here. A worker notes the time at which it had
 * its replica's answer and then sends its pulse, at the client's priority; the deadline's pulse is sent at the
 * supervisor's, and our code does not count on receiving the DONE pulse first. A voter that did not look at its channel for longer than the deadline
 * (with -k it writes the record, with fsync(), while a request is out) would find the deadline passed and
 * take replicas out as late whose answers had come in time. An answer counts as late only if it came late.
 * With -k only (decision 55). Without -k the deadline is acted on as on main: a replica whose worker's DONE
 * pulse has not been received by then is late, and no entry is freed before every DONE pulse of it is in.
 */
static void take_answers_in_time(void)
{
    for (int i = 0; i < TMR_WINDOW; i++) {
        request_t *rq = &g.request[i];

        for (int slot = 0; slot < TMR_SLOTS; slot++) {
            uint64_t seq = rq->seq;
            uint64_t at;
            uint32_t gen;

            if (!rq->in_use || !in(rq->handed, slot) || in(rq->released, slot)) {
                continue;
            }
            (void)pthread_mutex_lock(&g.replica[slot].mtx);
            at = rq->done_ns[slot];
            gen = rq->done_gen[slot];
            (void)pthread_mutex_unlock(&g.replica[slot].mtx);
            if (at == 0 || at > rq->deadline_ns) {
                continue; /* no answer yet, or one that came after the deadline: late */
            }
            for (int j = 0; j < TMR_WINDOW; j++) {
                if (taken_early[slot][j] == 0) {
                    taken_early[slot][j] = seq;
                    break;
                }
            }
            take_done(rq, slot, gen & 0xFFFFu);
        }
    }
    settle_faults();
}

/*
 * The deadline timer expired: every replica that still owes an overdue
 * request an answer is faulty, and so is one that was started and has not
 * connected in time, and one that owes a resync an answer.
 */
static void on_deadline(void)
{
    uint64_t now = deadline_now();

    deadline_fired();
    if (keep_on()) {
        take_answers_in_time(); /* -k only (decision 55) */
    }
    /* Oldest overdue request first, so the log names the request the replica actually stopped at. */
    for (;;) {
        request_t *next = NULL;
        vote_result_t r;

        for (int i = 0; i < TMR_WINDOW; i++) {
            request_t *rq = &g.request[i];

            if (rq->in_use && rq->vote.reported != rq->vote.expected && now >= rq->deadline_ns
                && (next == NULL || rq->seq < next->seq)) {
                next = rq;
            }
        }
        if (next == NULL) {
            break;
        }
        r = vote_deadline(&next->vote, TMR_FAIL_DEADLINE);
        apply_result(next, &r);
    }
    settle_faults();
    lifecycle_deadline(now);
    resync_deadline(now);
    settle_faults();
}

/* Replicas that were found dead while they were in the voting set: that is a fault. */
static void on_died(unsigned died)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (in(died, i)) {
            condemn(i, FAULT_CRASH, g.next_seq, "died");
        }
    }
    settle_faults();
}

/*
 * A command from the ctl file (statusdev.c). It arrives as a pulse, so that
 * this thread stays the only one that changes the group.
 *
 *   reset           in SAFE_STOP: the group is formed anew from three new
 *                   replicas, and the service's state is given up
 *                   (lifecycle_reform). Otherwise: every FAILED slot may be
 *                   started again; nothing else is touched
 *   restart <slot>  a FAILED slot may be started again. A HEALTHY replica is
 *                   taken out and replaced, with the state of the two
 *                   others, if all three are healthy and a replica that is
 *                   taken out can come back; otherwise taking one out would
 *                   leave the group with two for good, or with fewer than
 *                   two, and the command is refused
 * A command that is refused changes nothing; it is counted and logged.
 */
/*
 * Why "restart <slot>" cannot be carried out now, or NULL if it can: the slot is FAILED and may be started
 * again (*failed is then true), or its replica is healthy, all three are, and a replica that is taken out
 * of this group comes back. "program <slot> <path>" is taken under the same conditions and no others, so
 * that a program is never set for a slot at a moment when the operator could not also start it.
 */
static const char *restart_refusal(int slot, bool *failed)
{
    const replica_t *rp = &g.replica[slot];
    unsigned healthy = 0;
    bool comes_back = g.restart == RESTART_STATELESS || (g.restart == RESTART_RESYNC && g.contract == CONTRACT_YES);

    for (int i = 0; i < TMR_SLOTS; i++) {
        healthy += g.replica[i].lc.state == LC_HEALTHY ? 1u : 0u;
    }
    *failed = false;
    if (!g.serving) {
        return "the group is still forming";
    }
    if (g.safe_stop) {
        return "the group is in SAFE_STOP; only a reset ends that";
    }
    if (rp->lc.state == LC_FAILED) {
        *failed = true;
        return NULL;
    }
    if (rp->lc.state != LC_HEALTHY) {
        return "the slot has no healthy replica to replace";
    }
    if (healthy < TMR_SLOTS) {
        return "fewer than three replicas are healthy; taking one out would leave fewer than two to agree";
    }
    if (!comes_back) {
        return "a replica that is taken out of this group does not come back";
    }
    return NULL;
}

static void on_operator(long value)
{
    int cmd = (int)(value & 0xFF);
    int slot = (int)((value >> 8) & 0xFF);
    const char *refused = NULL;
    char what[24];
    bool failed = false;

    if (cmd == TMR_OP_RESET) {
        snprintf(what, sizeof what, "reset");
        if (!g.serving) {
            refused = "the group is still forming";
        } else if (g.reforming) {
            refused = "a reset is going on";
        } else if (g.safe_stop) {
            tmr_log("operator: reset accepted: the group is in SAFE_STOP and is formed anew from three new replicas; "
                    "the state the service had is given up");
            for (int i = 0; i < TMR_SLOTS; i++) {
                condemn(i, FAULT_OPERATOR, g.next_seq, "operator_reset"); /* those that are in the voting set */
            }
            keep_before_reform(); /* -k: what a proxy that began in SAFE_STOP found is stopped first */
            lifecycle_reform();
        } else {
            unsigned n = lifecycle_reset_failed(-1);

            tmr_log("operator: reset accepted: mode=%s, %u slot(s) were FAILED and may be started again",
                    tmr_mode_name(voter_mode()), n);
        }
    } else if (cmd == TMR_OP_RESTART && slot >= 0 && slot < TMR_SLOTS) {
        snprintf(what, sizeof what, "restart slot=%d", slot);
        refused = restart_refusal(slot, &failed);
        if (refused == NULL) {
            tmr_log("operator: restart slot=%d accepted", slot);
            if (failed) {
                (void)lifecycle_reset_failed(slot);
            } else {
                condemn(slot, FAULT_OPERATOR, g.next_seq, "operator_restart");
            }
        }
    } else if (cmd == TMR_OP_PROGRAM && slot >= 0 && slot < TMR_SLOTS) {
        replica_t *rp = &g.replica[slot];
        char path[TMR_PROGRAM_MAX];

        /* The path was left by the status thread (statusdev.c), which takes no second one until this is done. */
        (void)pthread_mutex_lock(&g.pub_mtx);
        memcpy(path, g.program_asked[slot], sizeof path);
        g.program_waiting[slot] = false;
        (void)pthread_mutex_unlock(&g.pub_mtx);
        path[sizeof path - 1u] = '\0';
        snprintf(what, sizeof what, "program slot=%d", slot);
        refused = restart_refusal(slot, &failed);
        if (refused == NULL) {
            /* It starts nothing. The slot's worker reads the program when it next starts a generation. */
            (void)pthread_mutex_lock(&rp->mtx);
            memcpy(rp->program, path, sizeof rp->program);
            (void)pthread_mutex_unlock(&rp->mtx);
            tmr_log("operator: program slot=%d accepted: its next generation is started from %s", slot, path);
        }
    } else {
        snprintf(what, sizeof what, "command %d", cmd);
        refused = "unknown command";
    }
    if (refused != NULL) {
        g.stats.ctl_refused++;
        tmr_warn("operator: %s refused: %s (mode=%s)", what, refused, tmr_mode_name(voter_mode()));
    } else {
        g.stats.ctl_accepted++;
    }
    settle_faults();
}

/* A client message has been received into rq->req. */
static void on_request(request_t *rq, rcvid_t rcvid, const struct _msg_info *info)
{
    unsigned set = healthy_mask();
    uint16_t type = 0;

    g.stats.received++;
    if (info->msglen >= (int64_t)sizeof type) {
        memcpy(&type, rq->req, sizeof type);
        if (type <= _IO_MAX) {
            /* A QNX I/O message. Answered as the 8.0 name_attach() example does. */
            (void)MsgError(rcvid, ENOSYS);
            g.stats.rejected++;
            return;
        }
    }
    if (info->msglen >= (int64_t)sizeof(struct tmr_ctl_hdr)) {
        struct tmr_ctl_hdr hdr;

        memcpy(&hdr, rq->req, sizeof hdr);
        if (hdr.type == TMR_CTL_TYPE && hdr.magic == TMR_CTL_MAGIC) {
            /*
             * The control messages are the proxy's own (PLAN 2.9). Passed on,
             * a SET_STATE would overwrite the state of all three replicas at
             * once, and they would agree on the result.
             */
            (void)MsgError(rcvid, EPERM);
            g.stats.rejected++;
            return;
        }
    }
    if (info->srcmsglen > (int64_t)TMR_MAX_REQUEST) {
        (void)MsgError(rcvid, EMSGSIZE);
        g.stats.rejected++;
        return;
    }
    if (g.safe_stop || (int)(set & 1u) + (int)((set >> 1) & 1u) + (int)((set >> 2) & 1u) < 2) {
        /* SAFE_STOP: with fewer than two replicas no answer can be voted, so none is given. */
        (void)MsgError(rcvid, EIO);
        g.stats.refused++;
        return;
    }

    rq->in_use = true;
    rq->replied = false;
    rq->seq = ++g.next_seq;
    rq->rcvid = rcvid;
    rq->priority = info->priority;
    rq->deadline_ns = deadline_now() + (uint64_t)g.deadline_ms * 1000000u;
    rq->req_len = (size_t)info->msglen;
    rq->reply_len = info->dstmsglen < (int64_t)TMR_MAX_REPLY ? (size_t)info->dstmsglen : TMR_MAX_REPLY;
    rq->handed = 0;
    rq->released = 0;
    if (keep_on()) {
        memset(rq->done_ns, 0, sizeof rq->done_ns); /* -k only: no worker has this request yet, so no lock is needed */
    }
    (void)vote_init(&rq->vote, set);
    g.undecided++;
    set = keep_test_slots(g.stats.received, rq->seq, set); /* all of them, unless a test asks for a death here */

    /* The same request goes to every healthy replica, in the same order as every other request. */
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if (!in(set, i)) {
            continue;
        }
        /* Zero-filled, so that the bytes a replica does not write compare equal (PLAN 2.4). */
        memset(rq->reply[i], 0, rq->reply_len);
        rq->handed |= 1u << i;
        rq->gen[i] = rp->gen;
        (void)pthread_mutex_lock(&rp->mtx);
        rp->fifo[(rp->head + rp->count) % TMR_WINDOW] = rq;
        rp->count++;
        (void)pthread_cond_signal(&rp->cv);
        (void)pthread_mutex_unlock(&rp->mtx);
    }
}

static void on_pulse(const struct _pulse *p)
{
    switch (p->code) {
    case _PULSE_CODE_DISCONNECT:
        /* _PULSE_CODE_DISCONNECT: the voter detaches the client's connection. */
        (void)ConnectDetach(p->scoid);
        return;
    case _PULSE_CODE_UNBLOCK:
        /* An unblock request: the voter does not end a request that is running on the replicas; the client gets the voted reply. */
        g.stats.unblock_ignored++;
        return;
    default:
        break;
    }
    if (p->code < _PULSE_CODE_MINAVAIL) {
        return; /* other pulses below _PULSE_CODE_MINAVAIL: the voter looks for a replica's death by the death pulse and by failed sends */
    }
    if (p->scoid != g.self_scoid) {
        g.stats.pulses_dropped++; /* a client sent a pulse; pulses are not replicated */
        return;
    }
    switch (p->code) {
    case TMR_PULSE_DONE:
        on_done(p->value.sival_long);
        break;
    case TMR_PULSE_DEADLINE:
        on_deadline();
        break;
    case TMR_PULSE_PROC_DEATH:
        /* The process-death pulse (lifecycle.c): ask about each of ours. */
        on_died(lifecycle_reap());
        break;
    case TMR_PULSE_SPAWNED:
    case TMR_PULSE_CONNECTED:
    case TMR_PULSE_START_FAILED:
    case TMR_PULSE_WORKER_IDLE:
        on_died(lifecycle_on_worker(p->code, p->value.sival_long));
        break;
    case TMR_PULSE_CTL_DONE:
        if (!keep_on_ctl_done(p->value.sival_long)) {
            resync_on_ctl_done(p->value.sival_long);
        }
        settle_faults();
        break;
    case TMR_PULSE_OPERATOR:
        on_operator(p->value.sival_long);
        break;
    case TMR_PULSE_SIGNAL:
        if (p->value.sival_int == TMR_SIG_STATS) {
            voter_print_stats();
        } else if (p->value.sival_int == TMR_SIG_QUIT) {
            voter_print_stats();
            tmr_shutdown(0);
        }
        break;
    default:
        break;
    }
}

/*
 * The intake guard. Returns the time at which it wants to look again, or 0
 * if intake is open now (rq != NULL) or the group is not serving yet.
 *
 * Intake is closed while a request is undecided, while the window is full,
 * during a resync and during a scrub. Each of these ends by a deadline: a
 * request is answered or refused by the request deadline (-d); a drain, of
 * a resync or of a scrub, waits for open requests and so ends by theirs; the
 * copy of a state, and the digests of a scrub, end by the resync deadline
 * (-R), which runs from the end of the drain. A resync and a scrub never
 * follow each other with intake closed all the while (resync.c says why).
 * So no stretch without intake is longer than d + R, give or take the time
 * until a killed replica is collected. The limit is twice that.
 *
 * If it passes, the reasoning above has a hole: a deadline was not armed, or
 * an answer that can never come is still being waited for. Every client
 * would then wait for ever and nothing would say so. This is the one place
 * that sees it, whatever the cause, so it says so and ends the proxy: its
 * clients get an error instead of silence, and whoever watches the group
 * sees a proxy that has stopped, with the reason in the log.
 *
 * One more second is allowed from the moment the limit is seen to have
 * passed. If the whole machine stood still for a while, every deadline in
 * here has passed at once when it runs again; the voter may still be waiting
 * for what was killed for that, and that moment must not be taken for a stall.
 */
#define INTAKE_GRACE_NS 1000000000u

static uint64_t intake_guard(const request_t *rq)
{
    static uint64_t closed_since;  /* 0: intake was open at the last look */
    static uint64_t overdue_since; /* 0, or when the limit was first seen to have passed */
    uint64_t limit = 2u * ((uint64_t)g.deadline_ms + g.resync_ms) * 1000000u;
    uint64_t now;
    unsigned open_requests = 0;
    unsigned ctl_out = 0;

    if (!g.serving || rq != NULL) {
        closed_since = 0;
        overdue_since = 0;
        return 0;
    }
    now = deadline_now();
    if (closed_since == 0) {
        closed_since = now;
    }
    if (now - closed_since < limit) {
        return closed_since + limit;
    }
    if (overdue_since == 0) {
        overdue_since = now;
    }
    if (now - overdue_since < INTAKE_GRACE_NS) {
        return overdue_since + INTAKE_GRACE_NS;
    }
    for (int i = 0; i < TMR_WINDOW; i++) {
        open_requests += g.request[i].in_use ? 1u : 0u;
    }
    for (int i = 0; i < TMR_SLOTS; i++) {
        ctl_out += g.replica[i].ctl_outstanding ? 1u : 0u;
    }
    tmr_fatal("no request has been taken for %llu ms; the limit is %llu ms, twice the sum of the request deadline "
              "and the resync deadline, and a second of grace. Something is being waited for that no deadline ends "
              "(undecided=%u open_requests=%u resync_step=%s control_messages_out=%u mode=%s)",
              (unsigned long long)((now - closed_since) / 1000000u), (unsigned long long)(limit / 1000000u),
              g.undecided, open_requests, resync_step_name(resync_step()), ctl_out, tmr_mode_name(voter_mode()));
}

void voter_run(void)
{
    for (;;) {
        struct _msg_info info;
        struct _pulse pulse;
        request_t *rq = NULL;
        rcvid_t rcvid;

        /* Start what should be running and go on with a resync. */
        lifecycle_maintain();
        resync_maintain();

        /*
         * Intake is open when the group is serving, no request is undecided,
         * the window has room and no resync and no scrub is going on. In SAFE_STOP it is
         * always open: a request is refused at once and reaches no replica.
         */
        if (g.serving && g.undecided == 0 && (g.safe_stop || !resync_busy())
            && (!keep_on() || g.safe_stop || voter_idle())) {
            /* -k: one request at a time, so that the replicas never differ by more than one (PLAN 13.13.3). */
            rq = free_request();
        }
        /* Set the timer for whatever is now pending, the guard on intake included, and show the result. */
        rearm_deadline(intake_guard(rq));
        status_publish();
        if (rq != NULL) {
            rcvid = MsgReceive(g.chid, rq->req, TMR_MAX_REQUEST, &info);
            if (rcvid == 0) {
                memcpy(&pulse, rq->req, sizeof pulse);
            }
        } else {
            rcvid = MsgReceivePulse(g.chid, &pulse, sizeof pulse, NULL) == -1 ? -1 : 0;
        }
        if (rcvid == -1) {
            if (errno == EINTR) {
                continue;
            }
            {
                int err = errno;

                keep_abandon("voter: receive", err); /* -k: the same case as a worker's pulse that fails */
                tmr_fatal("voter: receive: %s", strerror(err));
            }
        }
        if (rcvid == 0) {
            on_pulse(&pulse);
        } else {
            on_request(rq, rcvid, &info);
        }
    }
}
