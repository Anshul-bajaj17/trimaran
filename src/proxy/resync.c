/*
 * tmr_proxy state resync. PLAN.md section 3 (steps R3 to R7).
 *
 * A restarted replica X' has connected and answered PING. Before it may
 * vote it must hold exactly the state of the two replicas D and E that kept
 * running. The voter does that in four steps, and takes no client request
 * from its channel while it does; the requests of clients that send
 * meanwhile are taken afterwards.
 *
 *   drain     R3, R4. Intake is closed. Wait until no request is open: each
 *             has been answered, and D's and E's workers have finished with
 *             it. Nothing is in flight on any replica now. The drain has no
 *             deadline of its own and needs none: every open request has
 *             the request deadline (-d), and when that passes the replica
 *             that owes the answer is taken out, which closes the request.
 *   snapshot  R5. GET_STATE to D and to E. Both must give the same bytes.
 *             If they differ, one of them holds a wrong state and nothing
 *             says which: the resync is given up and snapshot_mismatch is
 *             counted.
 *   install   R6. SET_STATE to X' with those bytes.
 *   verify    R6. GET_STATE from X'. It must give the same bytes back.
 *   then R7:  X' is promoted, and intake opens again.
 *
 * The voter still sends nothing to a replica itself. Each control message is handed
 * to the replica's worker, which sends it and reports with a CTL_DONE pulse;
 * between the steps the voter is back in its loop and sees deaths and
 * deadlines as always.
 *
 * What can go wrong, and what follows:
 *
 *   X' fails (dies, answers with an error, gives back other bytes, does not
 *   answer in time): its start has failed, like a start that never
 *   connected. It is killed, the group goes on with D and E, and the next
 *   generation is tried while the restart budget lasts.
 *
 *   D and E disagree, or both refuse to give their state: the same, since
 *   X' cannot be given a state. Neither D nor E is taken out: they still
 *   agree on every answer they give, and a vote of two that stops agreeing
 *   refuses the request.
 *
 *   D or E fails (dies, does not answer in time): that is a second fault.
 *   One replica is left, so the group is in SAFE_STOP; X' is stopped.
 *
 * One deadline (-R) covers the copy: snapshot, install and verify. It runs
 * from the end of the drain, the moment the two healthy replicas are asked
 * for their state, so the time a client's slow request took is charged to
 * nobody. When it passes, whoever owes an answer at that moment is the
 * faulty one. A control message that is still out when its resync has been
 * given up keeps its deadline, and intake stays closed until its worker
 * reports: a request must not queue behind it and be taken for late.
 *
 * The state scrub (PLAN 3.5; -s <n>) uses the same cut and the same drain,
 * for a different question: do the three replicas still hold the same
 * state? A bit that flips in one replica's state is found by the vote only
 * when it changes an answer, and some never do. Every n requests, with
 * three healthy replicas:
 *
 *   scrub_drain   Intake is closed. Wait until no request is open, as above.
 *   scrub_digest  DIGEST to all three: each answers with a 64-bit digest of
 *                 its state. The digests are voted on. One that differs
 *                 from two that agree marks its replica faulty: it is taken
 *                 out, replaced and resynced like any other, before its
 *                 state has shown in an answer. If no two agree, fewer than
 *                 two replicas can be trusted: all three are taken out and
 *                 the group is in SAFE_STOP. Then intake opens again.
 *
 * A scrub that finds the three states equal writes no line in the log; the
 * status device counts it (scrubs_completed). Everything else a scrub finds
 * is logged.
 *
 * The digests have the resync deadline (-R), counted from the end of the
 * drain; a replica that owes its digest when it passes is taken out as for
 * a GET_STATE. A replica that is lost during a scrub leaves two digests: if
 * they agree nothing more happens, and if they differ it is counted
 * (scrub_mismatch) and nobody is taken out, because nothing says which of
 * the two is wrong; the pair goes on and refuses the first request on which
 * it disagrees, as after two different snapshots.
 *
 * A scrub and a resync never follow each other with intake closed all the
 * while, which is what keeps the longest closed stretch at one request
 * deadline plus one resync deadline (intake_guard() in voter.c):
 *   - a scrub begins only with three healthy replicas, so none is waiting
 *     for its state then;
 *   - no replica is started while a scrub is going on (lifecycle_maintain),
 *     so none can be waiting when it ends;
 *   - a completed resync has compared all three states byte for byte, which
 *     is more than a scrub does, so it sets the count of requests back: the
 *     next scrub is n requests away.
 *
 * Everything here runs in the voter thread.
 */
#include "proxy.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>

#include "digest.h"

static struct {
    int      step;        /* RESYNC_* */
    int      slot;        /* X' */
    uint32_t gen;         /* its generation */
    int      donor[2];    /* D and E */
    uint64_t deadline_ns; /* the copy must be over by then; set when the drain ends */
    unsigned waiting;     /* bit i: this step waits for slot i's answer to a control message */
    long     rc[TMR_SLOTS];  /* what each donor's GET_STATE came back with */
    int      err[TMR_SLOTS];
    size_t   len;         /* the snapshot's length; the bytes are in donor[0]'s ctl_reply */
    /* The scrub. */
    uint64_t scrub_seq;   /* g.next_seq when the last scrub began or the last resync was completed */
    uint64_t scrub_at;    /* the sequence number the scrub that is going on began at, for the log */
    unsigned asked;       /* bit i: slot i was asked for its digest */
    unsigned got;         /* bit i: slot i's answer is in rc, err and digest */
    uint64_t digest[TMR_SLOTS];
} rs;

int resync_step(void)
{
    return rs.step;
}

bool resync_scrubbing(void)
{
    return rs.step == RESYNC_SCRUB_DRAIN || rs.step == RESYNC_SCRUB_DIGEST;
}

void resync_scrub_restart(void)
{
    rs.scrub_seq = g.next_seq;
}

int resync_slot(void)
{
    return rs.step == RESYNC_IDLE || resync_scrubbing() ? -1 : rs.slot;
}

const char *resync_step_name(int step)
{
    switch (step) {
    case RESYNC_IDLE:
        return "idle";
    case RESYNC_DRAIN:
        return "drain";
    case RESYNC_SNAPSHOT:
        return "snapshot";
    case RESYNC_INSTALL:
        return "install";
    case RESYNC_VERIFY:
        return "verify";
    case RESYNC_SCRUB_DRAIN:
        return "scrub_drain";
    case RESYNC_SCRUB_DIGEST:
        return "scrub_digest";
    default:
        return "?";
    }
}

static bool ctl_outstanding(void)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (g.replica[i].ctl_outstanding) {
            return true;
        }
    }
    return false;
}

bool resync_busy(void)
{
    return rs.step != RESYNC_IDLE || ctl_outstanding();
}

/* Hands one control message to the replica's worker. The answer comes as a CTL_DONE pulse. */
static void ctl_send(replica_t *rp, unsigned op, const uint8_t *payload, size_t len)
{
    rp->ctl_outstanding = true;
    rp->ctl_id = ++g.ctl_seq;
    rp->ctl_op = op;
    rp->ctl_deadline_ns = rs.deadline_ns;
    rs.waiting |= 1u << rp->slot;
    (void)pthread_mutex_lock(&rp->mtx);
    rp->ctl.pending = true;
    rp->ctl.id = rp->ctl_id;
    rp->ctl.op = op;
    rp->ctl.payload = payload;
    rp->ctl.payload_len = len;
    (void)pthread_cond_signal(&rp->cv);
    (void)pthread_mutex_unlock(&rp->mtx);
}

static void enter(int step)
{
    rs.step = step;
    rs.waiting = 0;
}

/* R5: ask both healthy replicas for their state. The resync deadline runs from here. */
static void snapshot(void)
{
    enter(RESYNC_SNAPSHOT);
    rs.deadline_ns = deadline_now() + (uint64_t)g.resync_ms * 1000000u;
    tmr_log("resync: slot=%d gen=%u step=snapshot from slots %d and %d", rs.slot, (unsigned)rs.gen, rs.donor[0],
            rs.donor[1]);
    ctl_send(&g.replica[rs.donor[0]], TMR_CTL_GET_STATE, NULL, 0);
    ctl_send(&g.replica[rs.donor[1]], TMR_CTL_GET_STATE, NULL, 0);
}

/* R3: the cut. From here until the resync is over, the voter takes no client request. */
static void begin(int slot)
{
    int n = 0;

    rs.slot = slot;
    rs.gen = g.replica[slot].gen;
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (lc_votes(g.replica[i].lc.state) && n < 2) {
            rs.donor[n++] = i;
        }
    }
    rs.deadline_ns = 0;
    rs.len = 0;
    g.stats.resyncs_started++;
    enter(RESYNC_DRAIN);
    tmr_log("resync: slot=%d gen=%u step=drain intake closed", slot, (unsigned)rs.gen);
}

static bool all_healthy(void)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (g.replica[i].lc.state != LC_HEALTHY) {
            return false;
        }
    }
    return true;
}

/* A scrub is over: nothing of it is waited for any more, and the next one is counted from where it began. */
static void scrub_end(void)
{
    enter(RESYNC_IDLE);
    rs.asked = 0;
    rs.got = 0;
}

/* The cut of a scrub: as for a resync, the voter takes no client request from here on. */
static void scrub_begin(void)
{
    rs.scrub_seq = g.next_seq;
    rs.scrub_at = g.next_seq;
    rs.asked = 0;
    rs.got = 0;
    rs.deadline_ns = 0;
    g.stats.scrubs_started++;
    enter(RESYNC_SCRUB_DRAIN);
}

/* The drain of a scrub is over: ask every replica for the digest of its state. The deadline runs from here. */
static void scrub_ask(void)
{
    if (!all_healthy()) {
        /* Cannot be: a replica that left during the drain ended the scrub (scrub_lost). Compare nothing. */
        g.stats.scrubs_aborted++;
        tmr_log("scrub aborted: seq=%llu step=drain kind=not_triplex", (unsigned long long)rs.scrub_at);
        scrub_end();
        return;
    }
    enter(RESYNC_SCRUB_DIGEST);
    rs.deadline_ns = deadline_now() + (uint64_t)g.resync_ms * 1000000u;
    for (int i = 0; i < TMR_SLOTS; i++) {
        rs.asked |= 1u << i;
        ctl_send(&g.replica[i], TMR_CTL_DIGEST, NULL, 0);
    }
}

/* Do the answers of slots a and b to DIGEST say the same? An error is an answer too, and equals the same error. */
static bool digests_equal(int a, int b)
{
    if (rs.rc[a] != rs.rc[b]) {
        return false;
    }
    return rs.rc[a] == 0 ? rs.digest[a] == rs.digest[b] : rs.err[a] == rs.err[b];
}

/* What slot i answered to DIGEST, for the log. */
static const char *digest_text(int i, char *buf, size_t size)
{
    if (rs.rc[i] == 0) {
        snprintf(buf, size, "digest=%016llx", (unsigned long long)rs.digest[i]);
    } else if (rs.rc[i] == -1) {
        snprintf(buf, size, "error(%s)", strerror(rs.err[i]));
    } else {
        snprintf(buf, size, "status(%ld)", rs.rc[i]);
    }
    return buf;
}

/*
 * Every digest that can still come is in: vote on them. The caller settles
 * the faults this notes (voter_condemn), as after any control message.
 */
static void scrub_conclude(void)
{
    unsigned long long seq = (unsigned long long)rs.scrub_at;
    int have[TMR_SLOTS];
    char ta[48];
    char tb[48];
    char tc[48];
    int n = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        if ((rs.got & (1u << i)) != 0) {
            have[n++] = i;
        }
    }
    scrub_end();
    if (n < 2) {
        g.stats.scrubs_aborted++;
        tmr_log("scrub aborted: seq=%llu step=digest kind=replicas_lost answers=%d", seq, n);
        return;
    }
    g.stats.scrubs_completed++;
    if (n == 2) {
        if (digests_equal(have[0], have[1])) {
            tmr_log("scrub completed: seq=%llu slots %d and %d hold %s; the third replica was lost on the way", seq,
                    have[0], have[1], digest_text(have[0], ta, sizeof ta));
        } else {
            g.stats.scrub_mismatch++;
            tmr_warn("scrub mismatch: count=%llu seq=%llu slot=%d holds %s, slot=%d holds %s; one of them holds a wrong "
                     "state and nothing says which", (unsigned long long)g.stats.scrub_mismatch, seq, have[0],
                     digest_text(have[0], ta, sizeof ta), have[1], digest_text(have[1], tb, sizeof tb));
        }
        return;
    }
    for (int odd = 0; odd < TMR_SLOTS; odd++) {
        int a = (odd + 1) % TMR_SLOTS;
        int b = (odd + 2) % TMR_SLOTS;

        if (!digests_equal(a, b)) {
            continue;
        }
        if (digests_equal(odd, a)) {
            /*
             * All three agree. Nothing is logged: a scrub that finds nothing is not an event, and with a
             * small -s its lines would outnumber the fault events in the log. scrubs_completed on
             * the status device counts it.
             */
            if (rs.rc[odd] != 0) {
                tmr_log("scrub: seq=%llu all three replicas answer DIGEST with %s; nothing was compared", seq,
                        digest_text(odd, ta, sizeof ta));
            }
        } else {
            /* Two agree and one differs: that one's state is wrong, though no answer has shown it yet. */
            tmr_warn("scrub: seq=%llu slot=%d holds %s; slots %d and %d hold %s", seq, odd,
                     digest_text(odd, ta, sizeof ta), a < b ? a : b, a < b ? b : a, digest_text(a, tb, sizeof tb));
            voter_condemn(odd, FAULT_SCRUB, "scrub_digest");
        }
        return;
    }
    /* No two agree. Fewer than two replicas can be trusted, and nothing says which one, if any. */
    tmr_warn("scrub: seq=%llu no two replicas hold the same state: slot 0 %s, slot 1 %s, slot 2 %s", seq,
             digest_text(0, ta, sizeof ta), digest_text(1, tb, sizeof tb), digest_text(2, tc, sizeof tc));
    for (int i = 0; i < TMR_SLOTS; i++) {
        voter_condemn(i, FAULT_SCRUB, "scrub_no_majority");
    }
}

/* A replica has left the voting set during a scrub: its digest is not waited for, and would not count. */
static void scrub_lost(int slot)
{
    if (rs.step == RESYNC_SCRUB_DRAIN) {
        /* Nothing has been asked yet. Two states are left, or fewer; a resync will compare them. */
        g.stats.scrubs_aborted++;
        tmr_log("scrub aborted: seq=%llu step=drain kind=not_triplex", (unsigned long long)rs.scrub_at);
        scrub_end();
        return;
    }
    rs.waiting &= ~(1u << slot);
    rs.got &= ~(1u << slot);
    if (rs.waiting == 0) {
        scrub_conclude();
    }
}

void resync_maintain(void)
{
    if (!g.serving || g.restart != RESTART_RESYNC || g.safe_stop) {
        return;
    }
    if (rs.step == RESYNC_IDLE && !ctl_outstanding() && lifecycle_voting() == 2) {
        for (int i = 0; i < TMR_SLOTS; i++) {
            if (g.replica[i].lc.state == LC_RESYNCING) {
                begin(i);
                break;
            }
        }
    }
    /* A scrub is due every scrub_every requests, and is made when all three replicas are healthy. */
    if (rs.step == RESYNC_IDLE && !ctl_outstanding() && g.scrub_every > 0 && g.contract == CONTRACT_YES
        && g.next_seq - rs.scrub_seq >= g.scrub_every && all_healthy()) {
        scrub_begin();
    }
    /* R4: the drain is over when no request is open. Often that is at once. */
    if (rs.step == RESYNC_DRAIN && voter_idle()) {
        snapshot();
    }
    /* A replica that became suspect during the drain has been cleared or taken out by now: the drain is
     * over only when the last open request is closed, and a scrub that lost a replica has ended (scrub_lost). */
    if (rs.step == RESYNC_SCRUB_DRAIN && voter_idle()) {
        scrub_ask();
    }
}

/* Called when the start of a replica has just failed. If it was the one being resynced, that resync is over. */
void resync_replica_lost(int slot, const char *why)
{
    if (rs.step == RESYNC_IDLE || resync_scrubbing() || rs.slot != slot) {
        return;
    }
    g.stats.resyncs_aborted++;
    tmr_warn("resync aborted: slot=%d gen=%u step=%s kind=%s mode=%s", slot, (unsigned)rs.gen,
             resync_step_name(rs.step), why, tmr_mode_name(voter_mode()));
    enter(RESYNC_IDLE);
}

/*
 * Called when a replica has just been taken out of the voting set. During a
 * resync that is one of the two that hold the state: with one left there is
 * nothing to check a snapshot against, so the new replica cannot be trusted
 * with it. The group is in SAFE_STOP already. During a scrub it is one of
 * the three that are compared: the scrub goes on with the two others.
 */
void resync_donor_lost(int slot)
{
    if (resync_scrubbing()) {
        scrub_lost(slot);
    } else if (rs.step != RESYNC_IDLE) {
        lifecycle_fail_start(rs.slot, "donor_lost");
    }
}

/* Are the two snapshots usable and equal? If not, says why in kind and returns false. */
static bool snapshots_agree(char *kind, size_t size)
{
    const replica_t *d = &g.replica[rs.donor[0]];
    const replica_t *e = &g.replica[rs.donor[1]];
    long a = rs.rc[d->slot];
    long b = rs.rc[e->slot];
    bool a_ok = a >= 0 && a <= (long)TMR_STATE_MAX;
    bool b_ok = b >= 0 && b <= (long)TMR_STATE_MAX;

    if (a_ok && b_ok && a == b && memcmp(d->ctl_reply, e->ctl_reply, (size_t)a) == 0) {
        rs.len = (size_t)a;
        return true;
    }
    if (a == -1 && b == -1 && rs.err[d->slot] == rs.err[e->slot]) {
        /* Both say the same no. Nothing is wrong with either; this service's state cannot be had. */
        snprintf(kind, size, "snapshot_error(%s)", strerror(rs.err[d->slot]));
        return false;
    }
    if (!a_ok && !b_ok && a == b) {
        snprintf(kind, size, "snapshot_error(length %ld)", a);
        return false;
    }
    g.stats.snapshot_mismatch++;
    tmr_warn("snapshot mismatch: count=%llu slot=%d gave %ld bytes digest=%016llx, slot=%d gave %ld bytes "
             "digest=%016llx; one of them holds a wrong state and nothing says which",
             (unsigned long long)g.stats.snapshot_mismatch, d->slot, a,
             a_ok ? (unsigned long long)tmr_digest64(d->ctl_reply, (size_t)a) : 0ull, e->slot, b,
             b_ok ? (unsigned long long)tmr_digest64(e->ctl_reply, (size_t)b) : 0ull);
    snprintf(kind, size, "snapshot_mismatch");
    return false;
}

void resync_on_ctl_done(long value)
{
    int slot = tmr_pack_slot(value);
    replica_t *rp;
    char why[80];
    long rc;
    int err;
    bool dead;

    if (slot < 0 || slot >= TMR_SLOTS || !g.replica[slot].ctl_outstanding
        || tmr_pack_seq(value) != (g.replica[slot].ctl_id & 0xFFFFFFFFFFull)) {
        tmr_log("ignored a CTL_DONE pulse that matches no control message (slot=%d)", slot);
        return;
    }
    rp = &g.replica[slot];
    rp->ctl_outstanding = false;
    rp->ctl_deadline_ns = 0;
    if (rs.step == RESYNC_IDLE || (rs.waiting & (1u << slot)) == 0) {
        return; /* the answer to a resync that has been given up */
    }
    rs.waiting &= ~(1u << slot);
    (void)pthread_mutex_lock(&rp->mtx);
    rc = rp->ctl.rc;
    err = rp->ctl.err;
    dead = rp->ctl.dead;
    (void)pthread_mutex_unlock(&rp->mtx);

    switch (rs.step) {
    case RESYNC_SCRUB_DIGEST:
        if (dead) {
            /* It died with the question. Taking it out goes on with the scrub (resync_donor_lost). */
            snprintf(why, sizeof why, "digest_send_error(%s)", strerror(err));
            voter_condemn(slot, FAULT_CRASH, why);
            if (lc_votes(rp->lc.state)) {
                return;
            }
        } else {
            rs.rc[slot] = rc;
            rs.err[slot] = err;
            rs.digest[slot] = 0;
            if (rc == 0) {
                memcpy(&rs.digest[slot], rp->ctl_reply, sizeof rs.digest[slot]);
            }
            rs.got |= 1u << slot;
        }
        if (rs.waiting == 0) {
            scrub_conclude();
        }
        break;
    case RESYNC_SNAPSHOT:
        if (dead) {
            /* A second fault. Taking the replica out ends this resync (resync_donor_lost). */
            snprintf(why, sizeof why, "get_state_send_error(%s)", strerror(err));
            voter_condemn(slot, FAULT_CRASH, why);
            return;
        }
        rs.rc[slot] = rc;
        rs.err[slot] = err;
        if (rs.waiting != 0) {
            return; /* the other one's answer is still to come */
        }
        if (!snapshots_agree(why, sizeof why)) {
            lifecycle_fail_start(rs.slot, why);
            return;
        }
        enter(RESYNC_INSTALL);
        /* Each healthy replica's size and digest, worked out from its own answer: the log shows the check. */
        tmr_log("resync: slot=%d gen=%u step=install bytes=%zu digest=%016llx from slot=%d bytes=%ld digest=%016llx "
                "and slot=%d bytes=%ld digest=%016llx", rs.slot, (unsigned)rs.gen, rs.len,
                (unsigned long long)tmr_digest64(g.replica[rs.donor[0]].ctl_reply, rs.len), rs.donor[0],
                rs.rc[rs.donor[0]], (unsigned long long)tmr_digest64(g.replica[rs.donor[0]].ctl_reply,
                                                                    (size_t)rs.rc[rs.donor[0]]),
                rs.donor[1], rs.rc[rs.donor[1]],
                (unsigned long long)tmr_digest64(g.replica[rs.donor[1]].ctl_reply, (size_t)rs.rc[rs.donor[1]]));
        ctl_send(&g.replica[rs.slot], TMR_CTL_SET_STATE, g.replica[rs.donor[0]].ctl_reply, rs.len);
        break;
    case RESYNC_INSTALL:
        if (dead) {
            snprintf(why, sizeof why, "set_state_send_error(%s)", strerror(err));
        } else if (rc == -1) {
            snprintf(why, sizeof why, "set_state_error(%s)", strerror(err));
        } else if (rc != 0) {
            snprintf(why, sizeof why, "set_state_error(status %ld)", rc);
        } else {
            enter(RESYNC_VERIFY);
            tmr_log("resync: slot=%d gen=%u step=verify", rs.slot, (unsigned)rs.gen);
            ctl_send(rp, TMR_CTL_GET_STATE, NULL, 0);
            break;
        }
        lifecycle_fail_start(slot, why);
        break;
    case RESYNC_VERIFY:
        if (dead) {
            snprintf(why, sizeof why, "get_state_send_error(%s)", strerror(err));
            lifecycle_fail_start(slot, why);
        } else if (rc < 0 || (size_t)rc != rs.len
                   || memcmp(rp->ctl_reply, g.replica[rs.donor[0]].ctl_reply, rs.len) != 0) {
            lifecycle_fail_start(slot, "verify_mismatch");
        } else {
            /* R7. The next request is sent to all three. All three states have just been compared: the
             * next scrub is counted from here. */
            enter(RESYNC_IDLE);
            rs.scrub_seq = g.next_seq;
            g.stats.resyncs_completed++;
            lifecycle_promote(slot);
            tmr_log("resync completed: slot=%d gen=%u bytes=%zu digest=%016llx state=HEALTHY mode=%s", slot,
                    (unsigned)rp->gen, rs.len, (unsigned long long)tmr_digest64(rp->ctl_reply, rs.len),
                    tmr_mode_name(voter_mode()));
        }
        break;
    default:
        break;
    }
}

void resync_deadline(uint64_t now)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        if (!rp->ctl_outstanding || rp->ctl_deadline_ns == 0 || now < rp->ctl_deadline_ns) {
            continue;
        }
        rp->ctl_deadline_ns = 0; /* acted on once; the replica is killed, and the voter waits for its worker's CTL_DONE */
        if (lc_votes(rp->lc.state) && rp->ctl_op == TMR_CTL_DIGEST) {
            voter_condemn(i, FAULT_TIMEOUT, "digest_timeout");
        } else if (lc_votes(rp->lc.state)) {
            voter_condemn(i, FAULT_TIMEOUT, "get_state_timeout");
        } else if (rp->lc.state == LC_RESYNCING) {
            lifecycle_fail_start(i, "timeout");
        }
    }
}

uint64_t resync_next_deadline(void)
{
    uint64_t earliest = 0;

    for (int i = 0; i < TMR_SLOTS; i++) {
        const replica_t *rp = &g.replica[i];

        if (rp->ctl_outstanding && rp->ctl_deadline_ns != 0 && (earliest == 0 || rp->ctl_deadline_ns < earliest)) {
            earliest = rp->ctl_deadline_ns;
        }
    }
    return earliest;
}
