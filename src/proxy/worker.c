/*
 * tmr_proxy worker thread: one per replica slot. PLAN.md sections 2.1, 2.3
 * and 3.1 (steps R1 and R2).
 *
 * A worker is the only thread that calls posix_spawn(), name_open() and
 * MsgSend() for its replica. It does four things,
 * each on the voter's order, which it finds under the slot's mutex:
 *
 *   a job in the FIFO     send it to the replica, store the result in the
 *                         request, tell the voter with a DONE pulse. Jobs
 *                         are sent strictly one at a time and in order.
 *   a control message     GET_STATE or SET_STATE of the resync (PLAN section
 *                         3): send it, store the result, tell the voter
 *                         with a CTL_DONE pulse. There is at most one, and
 *                         the voter orders it only when the FIFO is empty
 *                         and stays empty.
 *   retire_gen            the generation it is connected to is finished
 *                         with: send it nothing more, give every job still
 *                         queued back unsent, detach the connection, then
 *                         tell the voter with a WORKER_IDLE pulse.
 *   want_gen              start that generation: spawn the process (SPAWNED
 *                         pulse), connect to its name, send it PING if the
 *                         restart policy is "resync", and report CONNECTED,
 *                         with what PING came back with, or START_FAILED.
 *
 * The voter orders a new generation only after WORKER_IDLE for the one
 * before, so a job can never reach a generation it was not queued for.
 *
 * Every job taken from the FIFO produces exactly one DONE pulse, whether it
 * was sent or not, and every control message exactly one CTL_DONE pulse. The
 * voter relies on that to know when a request's buffers, or a state buffer,
 * are no longer in use by any worker. One exception, with -k only (decision
 * 55; without -k this is as on main): at a deadline the voter may take a
 * worker's answer from the note the worker makes under the slot's mutex (the
 * time and the generation), and free the request's entry before that
 * worker's DONE pulse comes. So with -k a worker takes everything its pulse
 * needs under the mutex with its note, and does not touch the entry after.
 * The voter drops the late pulse of an answer it took that way.
 */
#include "proxy.h"

#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>

extern char **environ;

#define CONNECT_RETRY_MS 10u /* between two tries to open a starting replica's name */

/*
 * Serialises starting a replica against opening a connection, so that our
 * code has marked each connection close-on-exec before another worker's
 * posix_spawn() runs.
 *
 * A new process is also made known (spawned_pid) before the lock is let go.
 * Shutdown takes the lock and keeps it, and so sees every replica there is.
 */
static pthread_mutex_t start_mtx = PTHREAD_MUTEX_INITIALIZER;

void worker_stop_spawning(void)
{
    (void)pthread_mutex_lock(&start_mtx);
}

static void sleep_ms(unsigned ms)
{
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000u), .tv_nsec = (long)(ms % 1000u) * 1000000L };
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

/*
 * The test hook TMR_TEST_WORKER_HOLD=<seq>:<slots>:<ms> (with -X; with -k and without): the worker of a slot
 * that is named waits, once, for the time given, after its replica's answer to the request with that sequence
 * number is in the request's entry and before its DONE pulse, as if the worker were delayed at that point. Without -X nothing is read from the environment and the
 * hook does nothing.
 */
static struct {
    uint64_t seq;
    unsigned slots;
    unsigned ms;
    bool     held[TMR_SLOTS]; /* each slot's worker is held once; each writes only its own */
} hold;

void worker_test_init(void)
{
    const char *v = g.test_hooks ? getenv("TMR_TEST_WORKER_HOLD") : NULL;
    unsigned long long n = 0;
    unsigned ms = 0;
    char slots[8] = "";

    if (v != NULL && sscanf(v, "%llu:%7[0-2]:%u", &n, slots, &ms) == 3) {
        hold.seq = n;
        hold.ms = ms;
        for (const char *c = slots; *c != '\0'; c++) {
            hold.slots |= 1u << (*c - '0');
        }
    }
}

static void test_hold(int slot, uint64_t seq)
{
    if (hold.seq == 0 || seq != hold.seq || (hold.slots & (1u << slot)) == 0 || hold.held[slot]) {
        return;
    }
    hold.held[slot] = true;
    tmr_log("test: the worker of slot %d is held %u ms after the answer of its replica to seq %llu, before its "
            "DONE pulse", slot, hold.ms, (unsigned long long)seq);
    sleep_ms(hold.ms);
}

static void pulse_voter(int code, long value)
{
    int forced = keep_test_pulse_fails();

    if (forced != 0 || MsgSendPulse(g.self_coid, -1, code, value) == -1) {
        int err = forced != 0 ? forced : errno;

        if (tmr_stopping()) {
            /*
             * The proxy is ending (tmr_shutdown() has begun) and the pulse to the voter failed; our code
             * expects this of a worker whose replica was killed on the way out. There is nobody left to
             * report to and nothing left to do.
             */
            for (;;) {
                (void)pause();
            }
        }
        /* -k: keep_abandon() takes some errors of this pulse for the proxy's own channel gone: a crash, not an error to latch. */
        keep_abandon("worker: MsgSendPulse to the voter", err);
        tmr_fatal("worker: MsgSendPulse to the voter: %s", strerror(err));
    }
}

static bool retired(replica_t *rp, uint32_t gen)
{
    bool r;

    (void)pthread_mutex_lock(&rp->mtx);
    r = rp->retire_gen >= gen;
    (void)pthread_mutex_unlock(&rp->mtx);
    return r;
}

/*
 * Spawns generation gen of the replica and connects to its name. Returns the
 * connection, or -1 if the replica did not come up or the voter gave up on
 * it first. There is no time limit in here: the start deadline is the
 * voter's, like every other deadline, and it ends the wait by retiring the
 * generation.
 *
 * A name is not proof of who answers to it: replicas of an earlier proxy
 * that was killed may still hold names that a new proxy gives out. So the connection is accepted only if the
 * process at the other end is the one this worker has just spawned.
 */
static int start_replica(replica_t *rp, uint32_t gen)
{
    posix_spawnattr_t attr;
    struct sched_param sp;
    sigset_t none;
    char name[TMR_NAME_MAX];
    char program[TMR_PROGRAM_MAX];
    char **argv;
    pid_t pid = 0;
    int rc;

    tmr_replica_name(name, sizeof name, rp->slot, gen);

    /*
     * The replica's command line is the service's own, with its attach name added at the end. The program
     * is the one of that command line, unless the operator has named another for this slot ("program
     * <slot> <path>" in the ctl file): then that one, with the same arguments.
     */
    (void)pthread_mutex_lock(&rp->mtx);
    memcpy(program, rp->program, sizeof program);
    (void)pthread_mutex_unlock(&rp->mtx);
    argv = calloc((size_t)g.svc_argc + 2u, sizeof *argv);
    if (argv == NULL) {
        tmr_fatal("out of memory");
    }
    for (int i = 0; i < g.svc_argc; i++) {
        argv[i] = g.svc_argv[i];
    }
    if (program[0] != '\0') {
        argv[0] = program;
    }
    argv[g.svc_argc] = name;

    /*
     * This thread blocks every signal; the replica is asked to start with
     * none blocked. It is also asked to start at a low base priority: the
     * worker sends each request at the priority of its client (PLAN 2.7).
     */
    memset(&sp, 0, sizeof sp);
    sp.sched_priority = g.replica_prio;
    (void)sigemptyset(&none);
    (void)posix_spawnattr_init(&attr);
    (void)posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSCHEDPARAM);
    (void)posix_spawnattr_setsigmask(&attr, &none);
    (void)posix_spawnattr_setschedparam(&attr, &sp);

    (void)pthread_mutex_lock(&start_mtx);
    rc = posix_spawnp(&pid, argv[0], NULL, &attr, argv, environ);
    (void)pthread_mutex_lock(&rp->mtx);
    rp->spawned_gen = gen;
    rp->spawned_pid = rc == 0 ? pid : 0;
    (void)pthread_mutex_unlock(&rp->mtx);
    (void)pthread_mutex_unlock(&start_mtx);
    (void)posix_spawnattr_destroy(&attr);
    free(argv);
    if (rc != 0) {
        tmr_warn("replica slot=%d gen=%u: cannot start %s: %s", rp->slot, (unsigned)gen,
                 program[0] != '\0' ? program : g.svc_argv[0], strerror(rc));
        return -1;
    }
    /* The voter can now kill and collect the process, whatever becomes of the rest of the start. */
    pulse_voter(TMR_PULSE_SPAWNED, tmr_pack(rp->slot, gen, 0));

    /* The worker tries to open the replica's name every CONNECT_RETRY_MS while it is not there (ENOENT). */
    while (!retired(rp, gen)) {
        int coid;

        (void)pthread_mutex_lock(&start_mtx);
        coid = name_open(name, 0);
        rc = errno;
        if (coid != -1) {
            (void)fcntl(coid, F_SETFD, FD_CLOEXEC);
        }
        (void)pthread_mutex_unlock(&start_mtx);
        if (coid != -1) {
            struct _server_info info;

            if (ConnectServerInfo(0, coid, &info) == coid && info.pid == pid) {
                return coid;
            }
            tmr_warn("replica slot=%d gen=%u pid=%d: the name %s belongs to another process (pid %d)", rp->slot,
                     (unsigned)gen, (int)pid, name, (int)info.pid);
            (void)name_close(coid);
            return -1;
        }
        if (rc != ENOENT) {
            tmr_warn("replica slot=%d gen=%u pid=%d: name_open(%s): %s", rp->slot, (unsigned)gen, (int)pid, name,
                     strerror(rc));
            return -1;
        }
        sleep_ms(CONNECT_RETRY_MS);
    }
    return -1;
}

/*
 * After a failed MsgSend(): our code asks ConnectServerInfo() about the
 * connection. If that fails or the connection is marked dead, the worker
 * counts the send as failed and the replica as gone; if not, it counts the -1 as the replica's answer (MsgError()), which
 * takes part in the vote.
 */
static bool connection_dead(int coid)
{
    struct _server_info info;

    if (ConnectServerInfo(0, coid, &info) != coid) {
        return true;
    }
    return (info.flags & _NTO_COF_DEAD) != 0;
}

/*
 * Sends PING to a replica that has just connected (PLAN 2.9). Returns
 * TMR_PING_CONTRACT if it answered as libtmr_replica does, TMR_PING_NO_CONTRACT
 * if it answered anything else, and -1 if the connection died over it.
 */
static int ping(int coid)
{
    struct tmr_ctl_hdr hdr = { (uint16_t)TMR_CTL_TYPE, (uint16_t)TMR_CTL_PING, TMR_CTL_MAGIC, 0, 0 };
    struct tmr_ctl_pong pong;
    long rc;

    memset(&pong, 0, sizeof pong);
    rc = MsgSend(coid, &hdr, sizeof hdr, &pong, sizeof pong);
    if (rc == -1) {
        /* An error from a live replica is an answer: a service that does not know the message. */
        return connection_dead(coid) ? -1 : TMR_PING_NO_CONTRACT;
    }
    return rc == 0 && pong.magic == TMR_CTL_MAGIC && pong.version == TMR_CTL_VERSION ? TMR_PING_CONTRACT
                                                                                    : TMR_PING_NO_CONTRACT;
}

void *worker_main(void *arg)
{
    replica_t *rp = arg;
    uint32_t gen = 0;       /* the generation this worker started last */
    int coid = -1;          /* its connection to that generation, or -1 */
    bool idle_owed = false; /* the voter has not been told yet that this generation is finished with */
    sigset_t all;
    char tname[16];

    /* The worker blocks every signal, so that it can take the result of a send as the replica's. */
    (void)sigfillset(&all);
    (void)pthread_sigmask(SIG_BLOCK, &all, NULL);
    snprintf(tname, sizeof tname, "worker%d", rp->slot);
    (void)pthread_setname_np(pthread_self(), tname);

    for (;;) {
        request_t *rq = NULL;
        uint32_t start = 0;
        bool let_go = false;
        bool ctl = false;
        bool finished; /* the generation is retired: nothing more is sent to it */
        struct tmr_ctl_hdr hdr = { (uint16_t)TMR_CTL_TYPE, 0, TMR_CTL_MAGIC, 0, 0 };
        const uint8_t *payload = NULL;
        uint64_t ctl_id = 0;

        (void)pthread_mutex_lock(&rp->mtx);
        for (;;) {
            finished = rp->retire_gen >= gen;
            if (rp->count > 0) {
                rq = rp->fifo[rp->head];
                rp->head = (rp->head + 1u) % TMR_WINDOW;
                rp->count--;
                break;
            }
            if (rp->ctl.pending) {
                rp->ctl.pending = false;
                ctl = true;
                ctl_id = rp->ctl.id;
                hdr.op = (uint16_t)rp->ctl.op;
                hdr.len = (uint32_t)rp->ctl.payload_len;
                payload = rp->ctl.payload;
                break;
            }
            if (idle_owed && finished) {
                let_go = true;
                break;
            }
            if (rp->want_gen > gen) {
                start = rp->want_gen;
                break;
            }
            (void)pthread_cond_wait(&rp->cv, &rp->mtx);
        }
        (void)pthread_mutex_unlock(&rp->mtx);

        if (rq != NULL) {
            long rc = -1;
            int err = ENOTCONN;
            bool dead = true;
            long done;

            /*
             * Take the client's priority before sending: the worker sends each
             * request at the priority its client has (PLAN 2.7).
             */
            (void)pthread_setschedprio(pthread_self(), rq->priority);

            if (coid != -1 && !finished) {
                rc = MsgSend(coid, rq->req, rq->req_len, rq->reply[rp->slot], rq->reply_len);
                err = rc == -1 ? errno : EOK;
                dead = rc == -1 && connection_dead(coid);
                if (dead) {
                    /* A failed send condemns this generation. It is never sent to again. */
                    (void)ConnectDetach(coid);
                    coid = -1;
                }
            }

            (void)pthread_mutex_lock(&rp->mtx);
            rq->send_rc[rp->slot] = rc;
            rq->send_errno[rp->slot] = err;
            rq->send_dead[rp->slot] = dead;
            if (keep_on()) { /* -k only (decision 55) */
                /*
                 * When the answer was here: the voter may look at its channel later than that (voter.c,
                 * on_deadline). From this note on the voter may vote this answer at a deadline, free the
                 * entry and give it to the next request (take_answers_in_time()). So the pulse's value is
                 * taken here, with the note, under the mutex, and this worker does not touch rq after its
                 * unlock.
                 */
                rq->done_gen[rp->slot] = gen;
                rq->done_ns[rp->slot] = deadline_now();
                done = tmr_pack(rp->slot, gen, rq->seq);
                (void)pthread_mutex_unlock(&rp->mtx);
                test_hold(rp->slot, tmr_pack_seq(done));
            } else {
                /* As on main: without -k the voter gives no entry to another request before this pulse is in. */
                (void)pthread_mutex_unlock(&rp->mtx);
                test_hold(rp->slot, rq->seq);
                done = tmr_pack(rp->slot, gen, rq->seq);
            }
            /* Sent at the client's priority, which this thread has. */
            pulse_voter(TMR_PULSE_DONE, done);
        } else if (ctl) {
            struct sched_param before;
            long rc = -1;
            int err = ENOTCONN;
            bool dead = true;
            int policy;

            /*
             * A resync holds every client up, so the worker sends this message
             * and its CTL_DONE pulse at the supervisor priority, above all of
             * them. Afterwards the thread is back at the priority it had.
             */
            (void)pthread_getschedparam(pthread_self(), &policy, &before);
            (void)pthread_setschedprio(pthread_self(), g.supervisor_prio);
            if (coid != -1 && !finished) {
                iov_t siov[2];
                iov_t riov[1];

                /* Zero-filled, so that bytes a replica announces and does not write cannot pass for a state. */
                memset(rp->ctl_reply, 0, TMR_STATE_MAX);
                SETIOV(&siov[0], &hdr, sizeof hdr);
                SETIOV_CONST(&siov[1], payload, hdr.len);
                SETIOV(&riov[0], rp->ctl_reply, TMR_STATE_MAX);
                rc = MsgSendv(coid, siov, hdr.len > 0 ? 2 : 1, riov, 1);
                err = rc == -1 ? errno : EOK;
                dead = rc == -1 && connection_dead(coid);
                if (dead) {
                    (void)ConnectDetach(coid);
                    coid = -1;
                }
            }
            (void)pthread_mutex_lock(&rp->mtx);
            rp->ctl.rc = rc;
            rp->ctl.err = err;
            rp->ctl.dead = dead;
            (void)pthread_mutex_unlock(&rp->mtx);
            pulse_voter(TMR_PULSE_CTL_DONE, tmr_pack(rp->slot, gen, ctl_id));
            (void)pthread_setschedprio(pthread_self(), before.sched_priority);
        } else if (let_go) {
            /* The FIFO is empty and stays empty: the voter queues nothing to a replica it has taken out. */
            if (coid != -1) {
                (void)ConnectDetach(coid);
                coid = -1;
            }
            idle_owed = false;
            pulse_voter(TMR_PULSE_WORKER_IDLE, tmr_pack(rp->slot, gen, 0));
        } else {
            int answer = TMR_PING_NOT_ASKED;

            gen = start;
            idle_owed = true;
            coid = start_replica(rp, gen);
            if (coid != -1 && g.restart == RESTART_RESYNC) {
                /* A replica that hangs here is killed at the start deadline, which is still running. */
                answer = ping(coid);
                if (answer == TMR_PING_CONTRACT && keep_on()) {
                    /* -k: what this proxy starts answers the proxy after it too, for a read. The replica is
                     * told by its proxy's own message and by nothing it inherited (tmr_replica.c). */
                    struct tmr_ctl_hdr hdr = { (uint16_t)TMR_CTL_TYPE, (uint16_t)TMR_CTL_KEEP, TMR_CTL_MAGIC, 0, 0 };

                    if (MsgSend(coid, &hdr, sizeof hdr, NULL, 0) != 0) {
                        if (connection_dead(coid)) {
                            answer = -1;
                        } else {
                            tmr_warn("slot=%d gen=%u did not take the message KEEP: a proxy started after this one "
                                     "will not be able to read its state", rp->slot, (unsigned)gen);
                        }
                    }
                }
                if (answer == -1) {
                    (void)ConnectDetach(coid);
                    coid = -1;
                }
            }
            pulse_voter(coid != -1 ? TMR_PULSE_CONNECTED : TMR_PULSE_START_FAILED,
                        tmr_pack(rp->slot, gen, coid != -1 ? (uint64_t)answer : 0));
        }
    }
}
