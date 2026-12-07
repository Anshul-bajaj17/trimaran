/*
 * lander_sim [-S <seed>] [-s <scene>] [-p <ms per tick>] [-w <ms>] [-K] [-D <dash name> -i <index>] <service>
 *
 * The client and the plant of the lander demo (PLAN.md 2.10). Each tick it
 * reads its sensors, asks the guidance registered as <service> for a
 * throttle, and moves the lander. The same program flies every lander: one
 * asks guidance.tmr, the proxy in front of three replicas; one guidance.single,
 * a single guidance_svc, restarted if it dies; one
 * guidance.bare, a single guidance_svc that nobody restarts. It cannot tell
 * which it is talking to.
 *
 * The plant moves only when the tick has its answer. The simulated time
 * stands still while the client waits for guidance, however long that is: a
 * request that waits for a state copy behind the proxy, or for the
 * watchdog, costs the lander no altitude. So a pause in the answers does
 * not show in the trajectory or in its hash. A real control loop runs
 * against a clock and would see such a pause as a late command.
 *
 * The oracle. The client runs its own fault-free copy of the guidance law
 * on the same sensor readings, and compares every answer it gets with it.
 * A difference is counted as a wrong answer delivered. The oracle is only a
 * measuring instrument: the lander flies by what guidance answered.
 *
 * The fallback. On a tick on which guidance gives no answer (an error, a
 * refusal, or no answer within the watchdog's limit, -w, default 2500 ms)
 * the lander flies by its built-in backup law. It goes on asking guidance
 * each tick, counts every tick without an answer, and returns to guidance
 * on the first tick that is answered again (client_throttle() in
 * lander_model.c). If the service's process has gone, the client opens the
 * name again each tick, so it finds a service that was started again. A
 * send that has not come back is left with its thread, and the lander flies
 * on.
 * The watchdog must be longer than the longest a proxy can take to answer
 * or refuse: a request that arrives as a resync begins waits for the drain
 * (up to one request deadline), the copy (up to the resync deadline) and
 * then its own request deadline. With the proxy's default settings that is
 * 2 x 100 + 1000 ms; the default leaves room above it.
 *
 *   -S  seed: the sensor noise, and the faults of the scene, come from it.
 *       Both landers of a run are given the same seed.
 *   -s  scene (1 to 4, or 9 for a run of the campaign): only printed here, with the scene's faults, so
 *       that the log says what was injected (the faults themselves are given
 *       to the services; see faultctl)
 *   -p  pace: one tick every this many milliseconds (default 0, as fast as
 *       guidance answers). The demo is paced so that it can be watched.
 *   -D  send each tick's telemetry to dash under this name, as lander -i
 *       (0 the comparison lander on the left, 1 the protected one)
 *   -K  the oracle for a service that may be started again while the lander
 *       flies (PLAN.md 13.6, 13.13.5; the fifth scene). Without -K the oracle
 *       steps on every tick, answered or not. With -K it is "the fault-free
 *       guidance, given the requests the service was given": it does not
 *       step on a tick on which nothing could be sent (no connection), and
 *       for a request that was sent and got no answer it keeps both
 *       possibilities, given and not given, until an answer shows which one
 *       the service is on. An answer that fits none of them is a wrong
 *       answer. That is what a client can know: an error on a request means
 *       no answer, never "not done". One more line is printed:
 *         lander_sim: <service> oracle=requests_given in_doubt=<n>
 *       with the number of requests that were sent and got no answer.
 *
 * Output: the fault plan, the first few wrong answers, each change between
 * guidance and the backup law (the first few), and at the end one line:
 *   lander_sim: service=<s> seed=<n> outcome=LANDED|CRASHED ticks=<t> touchdown_mmps=<v> fuel_permille=<f>
 *               wrong=<w> refused=<r> backup_from=<tick or 0> returns=<n> law=guidance|backup
 *               hash=<trajectory hash> landing=SOFT_LANDING|HARD_LANDING|CRASHED
 * outcome says whether the lander survived the touchdown; landing says how it came down, by the limits
 * of lander.h (landing_class()), where they are defined and nowhere else in the code.
 * refused is the number of ticks without an answer, backup_from the first
 * of them, returns how often guidance answered again after such a tick, and
 * law what the lander flew by on its last tick.
 * Exit status 0 when it has come down, whatever the outcome; the judgement
 * is the test's.
 */
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "lander.h"
#include "tmr/privilege.h"

#define OPEN_WAIT_MS 5000u
#define WRONG_SHOWN  5u
#define CHANGES_SHOWN 8u
#define ORACLE_MAX   8u /* -K: the states the service may be in, while requests are in doubt */

/* The one send in flight, between the tick loop and the sender thread. */
static struct {
    pthread_mutex_t mtx;
    pthread_cond_t  cv;
    int             coid;
    int             busy;      /* a request has been handed over and its send has not returned */
    int             ready;     /* a request is waiting to be sent */
    int             done;      /* the send of the current request has returned */
    guid_req_t      req;
    guid_rep_t      rep;
    long            status;
    int             err;
} tx;

static const char *service_name;

static void *sender(void *arg)
{
    (void)arg;
    (void)pthread_mutex_lock(&tx.mtx);
    for (;;) {
        guid_req_t req;
        guid_rep_t rep;
        long status;
        int err;

        while (!tx.ready) {
            (void)pthread_cond_wait(&tx.cv, &tx.mtx);
        }
        tx.ready = 0;
        req = tx.req;
        (void)pthread_mutex_unlock(&tx.mtx);

        memset(&rep, 0, sizeof rep);
        status = MsgSend(tx.coid, &req, sizeof req, &rep, sizeof rep);
        err = status == -1 ? errno : 0;

        (void)pthread_mutex_lock(&tx.mtx);
        tx.rep = rep;
        tx.status = status;
        tx.err = err;
        tx.done = 1;
        tx.busy = 0;
        (void)pthread_cond_broadcast(&tx.cv);
    }
    return NULL;
}

/*
 * Asks guidance for one tick. Returns 1 and fills rep if it answered, 0 if not; why says why not. If the
 * sender is still held by an earlier request, nothing is sent. *sent says whether the request was sent.
 */
static int ask(const guid_req_t *req, guid_rep_t *rep, unsigned watchdog_ms, char *why, size_t size, int *sent)
{
    struct timespec until;
    int answered = 0;

    *sent = 0;

    (void)pthread_mutex_lock(&tx.mtx);
    if (!tx.busy && tx.coid == -1) {
        /* The service's process had gone. Look for the name once; a service that was restarted has it again. */
        tx.coid = name_open(service_name, 0);
    }
    if (tx.coid == -1) {
        (void)pthread_mutex_unlock(&tx.mtx);
        snprintf(why, size, "no connection");
        return 0;
    }
    (void)pthread_mutex_unlock(&tx.mtx);
    (void)clock_gettime(CLOCK_MONOTONIC, &until);
    until.tv_sec += (time_t)(watchdog_ms / 1000u);
    until.tv_nsec += (long)(watchdog_ms % 1000u) * 1000000L;
    if (until.tv_nsec >= 1000000000L) {
        until.tv_sec++;
        until.tv_nsec -= 1000000000L;
    }
    (void)pthread_mutex_lock(&tx.mtx);
    if (tx.busy) {
        (void)pthread_mutex_unlock(&tx.mtx);
        snprintf(why, size, "the last request is still unanswered");
        return 0;
    }
    tx.req = *req;
    tx.busy = 1;
    tx.ready = 1;
    tx.done = 0;
    *sent = 1;
    (void)pthread_cond_broadcast(&tx.cv);
    while (!tx.done) {
        if (pthread_cond_timedwait(&tx.cv, &tx.mtx, &until) == ETIMEDOUT && !tx.done) {
            break;
        }
    }
    if (!tx.done) {
        snprintf(why, size, "no answer within %u ms", watchdog_ms);
    } else if (tx.status == -1) {
        snprintf(why, size, "%s", strerror(tx.err));
        if (tx.err == ESRCH || tx.err == EBADF) {
            /* The client takes ESRCH or EBADF for the server gone: it closes this connection. */
            (void)name_close(tx.coid);
            tx.coid = -1;
        }
    } else {
        *rep = tx.rep;
        answered = 1;
    }
    (void)pthread_mutex_unlock(&tx.mtx);
    return answered;
}

static int open_name(const char *name)
{
    for (unsigned waited = 0; waited < OPEN_WAIT_MS; waited += 10) {
        struct timespec ts = { 0, 10000000L };
        int coid = name_open(name, 0);

        if (coid != -1 || errno != ENOENT) {
            return coid;
        }
        (void)nanosleep(&ts, NULL);
    }
    return -1;
}

static void usage(void)
{
    fprintf(stderr, "usage: lander_sim [-S <seed>] [-s <scene>] [-p <ms per tick>] [-w <watchdog ms>] [-K] "
                    "[-D <dash name> -i <index>] <service>\n");
}

int main(int argc, char **argv)
{
    uint64_t seed = 1;
    int scene = 0;
    unsigned pace_ms = 0;
    unsigned watchdog_ms = 2500;
    const char *dash = NULL;
    int dash_coid = -1;
    unsigned index = 0;
    const char *service;
    guid_state_t oracle = { 0, 0, 0, 0 };
    guid_state_t cand[ORACLE_MAX]; /* -K: cand[0] is the oracle; the others while requests are in doubt */
    unsigned ncand = 1;
    unsigned in_doubt = 0;
    int keep = 0;
    client_t client = { 0, 0, 0, 0, 0 };
    unsigned changes = 0;
    uint64_t hash = LANDER_HASH0;
    uint32_t wrong = 0;
    struct timespec next;
    pthread_t thread;
    lander_t l;
    int down = 0;
    int opt;

    /* Not root, a user of its own, and no ability (include/tmr/privilege.h). */
    if (tmr_client_not_root("lander_sim") != 0) {
        return 1;
    }
    while ((opt = getopt(argc, argv, "S:s:p:w:D:i:K")) != -1) {
        switch (opt) {
        case 'S':
            seed = strtoull(optarg, NULL, 0);
            break;
        case 's':
            scene = atoi(optarg);
            break;
        case 'p':
            pace_ms = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'w':
            watchdog_ms = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'D':
            dash = optarg;
            break;
        case 'i':
            index = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'K':
            keep = 1;
            break;
        default:
            usage();
            return 2;
        }
    }
    if (argc - optind != 1 || watchdog_ms == 0) {
        usage();
        return 2;
    }
    service = argv[optind];
    service_name = service;
    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    cand[0] = oracle;

    {
        fault_t plan[FAULTS_MAX];
        int n = fault_plan(seed, scene, plan, FAULTS_MAX);

        printf("lander_sim: service=%s seed=%" PRIu64 " scene=%d faults=%d\n", service, seed, scene, n);
        for (int i = 0; i < n; i++) {
            printf("lander_sim: fault plan seed=%" PRIu64 " scene=%d #%d tick=%u kind=%s slot=%d bit=%d\n", seed,
                   scene, i + 1, (unsigned)plan[i].tick, fault_kind_name(plan[i].kind), plan[i].slot, plan[i].arg);
        }
    }

    {
        pthread_condattr_t ca;

        /* The watchdog's limit is on the monotonic clock. */
        (void)pthread_condattr_init(&ca);
        (void)pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
        (void)pthread_mutex_init(&tx.mtx, NULL);
        (void)pthread_cond_init(&tx.cv, &ca);
    }
    tx.coid = open_name(service);
    if (tx.coid == -1) {
        printf("lander_sim: name_open(%s): %s; flying by the backup law\n", service, strerror(errno));
    }
    if (pthread_create(&thread, NULL, sender, NULL) != 0) {
        fprintf(stderr, "lander_sim: cannot start the sender thread\n");
        return 1;
    }
    if (dash != NULL) {
        dash_coid = open_name(dash);
        if (dash_coid == -1) {
            printf("lander_sim: name_open(%s): %s; no telemetry\n", dash, strerror(errno));
        }
    }

    lander_init(&l);
    (void)clock_gettime(CLOCK_MONOTONIC, &next);
    while (!down && l.tick < LANDER_MAX_TICKS) {
        guid_req_t req = { GUID_MSG_TYPE, GUID_OP_STEP, l.tick + 1, 0, 0 };
        guid_rep_t rep;
        guid_rep_t want;
        char why[64];
        int answered;
        int sent;
        int is_wrong;
        int32_t throttle;

        lander_measure(&l, seed, &req.alt_mm, &req.vel_mmps);
        memset(&rep, 0, sizeof rep);
        if (!keep) {
            guid_step(&oracle, &req, &want);
            answered = ask(&req, &rep, watchdog_ms, why, sizeof why, &sent);
            is_wrong = answered && memcmp(&rep, &want, sizeof rep) != 0;
        } else {
            guid_state_t next_state[ORACLE_MAX];
            guid_rep_t wants[ORACLE_MAX];
            int hit = -1;

            for (unsigned i = 0; i < ncand; i++) {
                next_state[i] = cand[i];
                guid_step(&next_state[i], &req, &wants[i]);
            }
            want = wants[0];
            answered = ask(&req, &rep, watchdog_ms, why, sizeof why, &sent);
            for (unsigned i = 0; answered && hit == -1 && i < ncand; i++) {
                if (memcmp(&rep, &wants[i], sizeof rep) == 0) {
                    hit = (int)i;
                }
            }
            is_wrong = answered && hit == -1;
            if (hit != -1) {
                /* The answer shows which state the service is on. */
                cand[0] = next_state[hit];
                ncand = 1;
            } else if (answered) {
                /* The service was given the request, whatever it holds: every possibility steps. */
                for (unsigned i = 0; i < ncand; i++) {
                    cand[i] = next_state[i];
                }
            } else if (sent) {
                /*
                 * Sent, and no answer: the service may have been given the request or not. Each state it
                 * may be in stays, and the same state one request on is added. Past ORACLE_MAX the new
                 * ones are dropped: an answer that would have fitted one of them is then counted as
                 * wrong, so the count can only be too high, never too low.
                 */
                unsigned n = ncand;

                in_doubt++;
                for (unsigned i = 0; i < n && ncand < ORACLE_MAX; i++) {
                    cand[ncand++] = next_state[i];
                }
            }
            /* Nothing was sent: the service was given nothing, and nothing steps. */
        }
        if (is_wrong) {
            if (wrong++ < WRONG_SHOWN) {
                printf("lander_sim: %s tick=%u wrong answer: throttle=%d phase=%d tick=%u; the oracle says throttle=%d "
                       "phase=%d\n", service, (unsigned)req.tick, rep.throttle, rep.phase, (unsigned)rep.tick,
                       want.throttle, want.phase);
            }
        }
        if (!answered && !client.on_backup && changes++ < CHANGES_SHOWN) {
            printf("lander_sim: %s tick=%u no answer from guidance (%s); flying by the backup law until it answers "
                   "again\n", service, (unsigned)req.tick, why);
        } else if (answered && client.on_backup && changes++ < CHANGES_SHOWN) {
            printf("lander_sim: %s tick=%u guidance answers again, after %u ticks without an answer; flying by "
                   "guidance\n", service, (unsigned)req.tick, (unsigned)(req.tick - client.backup_since));
        }
        throttle = client_throttle(&client, req.tick, answered, rep.throttle, req.alt_mm, req.vel_mmps);
        down = lander_step(&l, throttle);
        hash = lander_hash(hash, &l, throttle);

        if (dash_coid != -1) {
            dash_msg_t m;

            memset(&m, 0, sizeof m);
            m.type = DASH_MSG_TYPE;
            m.index = (uint16_t)index;
            m.tick = l.tick;
            m.alt_mm = (int32_t)(l.alt_mm > 0 ? l.alt_mm : 0);
            m.vel_mmps = (int32_t)l.vel_mmps;
            m.throttle = throttle;
            m.fuel_permille = (int32_t)(l.fuel * 1000 / LANDER_FUEL0);
            m.wrong = wrong;
            m.refused = client.refused;
            m.backup_from = client.backup_from;
            m.backup_since = client.backup_since;
            m.outcome = !down ? OUTCOME_FLYING : -l.vel_mmps <= LANDER_SAFE_MMPS ? OUTCOME_LANDED : OUTCOME_CRASHED;
            m.touchdown_mmps = down ? (int32_t)-l.vel_mmps : 0;
            if (MsgSend(dash_coid, &m, sizeof m, NULL, 0) == -1) {
                dash_coid = -1; /* the dash has gone; fly on without it */
            }
        }
        if (pace_ms > 0) {
            next.tv_nsec += (long)pace_ms * 1000000L;
            while (next.tv_nsec >= 1000000000L) {
                next.tv_sec++;
                next.tv_nsec -= 1000000000L;
            }
            while (clock_nanosleep(CLOCK_MONOTONIC, (int)TIMER_ABSTIME, &next, NULL) == EINTR) {
            }
        }
    }
    if (keep) {
        printf("lander_sim: %s oracle=requests_given in_doubt=%u\n", service, in_doubt);
    }
    printf("lander_sim: service=%s seed=%" PRIu64 " outcome=%s ticks=%u touchdown_mmps=%lld fuel_permille=%lld "
           "wrong=%u refused=%u backup_from=%u returns=%u law=%s hash=%016" PRIx64 " landing=%s\n",
           service, seed, !down ? "NOT_DOWN" : -l.vel_mmps <= LANDER_SAFE_MMPS ? "LANDED" : "CRASHED", (unsigned)l.tick,
           (long long)-l.vel_mmps, (long long)(l.fuel * 1000 / LANDER_FUEL0), wrong, (unsigned)client.refused,
           (unsigned)client.backup_from, (unsigned)client.returns, client.on_backup ? "backup" : "guidance", hash,
           landing_name(down ? landing_class(-l.vel_mmps) : LANDING_NONE));
    /* A sending thread that is still waiting for an answer is not waited for. */
    _exit(0);
}
