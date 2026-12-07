/*
 * pump_sim [-S <seed>] [-s <scene>] [-p <ms per tick>] [-w <ms>] [-K <ms>] [-D <dash name> -i <index>] <service>
 *
 * The client and the pump of the infusion pump simulation (PLAN.md 6.8). A
 * simulation: not a medical device, and not written to any standard.
 *
 * Each tick it sends the dose service registered as <service> the flow it
 * measured during the last tick, gets the rate to run, and runs the pump at
 * it. The pump keeps the true volume delivered. The same program runs every
 * pump: one asks dose.tmr, the proxy in front of three replicas; one
 * dose.single, a single dose_svc, restarted if it dies; one
 * dose.bare, a single dose_svc that nobody restarts. It cannot tell which
 * it is talking to.
 *
 * The pump moves only when the tick has its answer: simulated time stands
 * still while the client waits, as in the lander.
 *
 * The oracle. The client runs its own fault-free copy of the dose law on the
 * same requests and compares every answer with it; a difference is counted
 * as a wrong answer delivered. It only measures: the pump runs at the rate
 * the service answered.
 *
 * On any error from the dose service (an error, a refusal, or no answer
 * within the watchdog's limit, -w, default 2500 ms) the client stops the
 * pump, raises an alarm, and stays stopped: it sends nothing more.
 *
 * The infusion ends when the service answers that the prescription is
 * delivered, or when the pump stops with its alarm. A pump whose true volume
 * has passed the over-infusion limit of pump.h runs on: the client does not
 * know the truth is wrong, and the volume in the last line is what was given.
 * The simulation itself ends a run at its cap, three times the prescribed
 * volume (pump.h), and after PUMP_MAX_TICKS ticks; a run ended by the cap
 * says so.
 *
 *   -S  seed: the pump's small deviations, and the faults of the scene, come from it
 *   -s  scene (1 to 4): only printed here, with the scene's faults
 *   -p  pace: one tick every this many milliseconds (default 0)
 *   -D  send each tick's state to pump_dash under this name, as pump -i (0 the comparison pump on the
 *       left, 1 the protected one)
 *   -K  after the alarm, look for the service's name again for up to <ms> milliseconds, and say whether
 *       it is there (PLAN.md 13.13.5). The pump stays stopped either way and sends nothing: its last
 *       request got no answer, so the service may have counted the flow in it or not, and a request that
 *       adds to a count must not be sent twice. A person compares the pump's count with the service's
 *       before the infusion goes on. This is what this client must do when its service's proxy is
 *       started again; the lander, whose requests may be lost, goes on (lander_sim -K).
 *
 * Output: the fault plan, the first few wrong answers, the alarm, and at the end one line:
 *   pump_sim: service=<s> seed=<n> outcome=DELIVERED_AS_PRESCRIBED|UNDER_INFUSION|OVER_INFUSION|STOPPED_WITH_ALARM
 *             ticks=<t> delivered_ul=<truth> prescribed_ul=<v> max_rate_ul=<r> wrong=<w> refused=<0|1>
 *             alarm_tick=<tick or 0> finished=<0|1> capped=<0|1> hash=<trajectory hash>
 * outcome is by the limits of pump.h (pump_outcome()), where they are defined and nowhere else in the
 * code; finished says whether the service said the prescription was delivered, capped whether the
 * simulation ended the run at its cap.
 * Exit status 0 when the infusion has ended, whatever the outcome; the judgement is the test's.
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

#include "pump.h"
#include "tmr/privilege.h"

#define OPEN_WAIT_MS 5000u
#define WRONG_SHOWN  5u

/* The one send in flight, between the tick loop and the sender thread. */
static struct {
    pthread_mutex_t mtx;
    pthread_cond_t  cv;
    int             coid;
    int             busy;      /* a request has been handed over and its send has not returned */
    int             ready;     /* a request is waiting to be sent */
    int             done;      /* the send of the current request has returned */
    dose_req_t      req;
    dose_rep_t      rep;
    long            status;
    int             err;
} tx;

static const char *service_name;

static void *sender(void *arg)
{
    (void)arg;
    (void)pthread_mutex_lock(&tx.mtx);
    for (;;) {
        dose_req_t req;
        dose_rep_t rep;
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
 * Asks the dose service for one tick. Returns 1 and fills rep if it answered, 0 if not; why says why not. If the
 * sender is still held by an earlier request, nothing is sent.
 */
static int ask(const dose_req_t *req, dose_rep_t *rep, unsigned watchdog_ms, char *why, size_t size)
{
    struct timespec until;
    int answered = 0;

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
    fprintf(stderr, "usage: pump_sim [-S <seed>] [-s <scene>] [-p <ms per tick>] [-w <watchdog ms>] [-K <ms>] "
                    "[-D <dash name> -i <index>] <service>\n");
}

int main(int argc, char **argv)
{
    uint64_t seed = 1;
    int scene = 0;
    unsigned pace_ms = 0;
    unsigned watchdog_ms = 2500;
    unsigned look_ms = 0; /* -K */
    const char *dash = NULL;
    int dash_coid = -1;
    unsigned index = 0;
    const char *service;
    dose_state_t oracle;
    uint64_t hash = PUMP_HASH0;
    uint32_t wrong = 0;
    uint32_t alarm_tick = 0;
    int finished = 0;
    int32_t flow = 0;
    int32_t phase = DOSE_PHASE_RAMP;
    struct timespec next;
    pthread_t thread;
    pump_t p;
    int opt;

    /* Not root, a user of its own, and no ability (include/tmr/privilege.h). */
    if (tmr_client_not_root("pump_sim") != 0) {
        return 1;
    }
    while ((opt = getopt(argc, argv, "S:s:p:w:D:i:K:")) != -1) {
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
            look_ms = (unsigned)strtoul(optarg, NULL, 10);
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

    {
        pfault_t plan[PFAULTS_MAX];
        int n = pump_fault_plan(seed, scene, plan, PFAULTS_MAX);

        printf("pump_sim: service=%s seed=%" PRIu64 " scene=%d faults=%d\n", service, seed, scene, n);
        for (int i = 0; i < n; i++) {
            printf("pump_sim: fault plan seed=%" PRIu64 " scene=%d #%d tick=%u kind=%s slot=%d bit=%d\n", seed,
                   scene, i + 1, (unsigned)plan[i].tick, pfault_kind_name(plan[i].kind), plan[i].slot, plan[i].arg);
        }
    }

    {
        pthread_condattr_t ca;

        (void)pthread_condattr_init(&ca);
        (void)pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
        (void)pthread_mutex_init(&tx.mtx, NULL);
        (void)pthread_cond_init(&tx.cv, &ca);
    }
    tx.coid = open_name(service);
    if (tx.coid == -1) {
        printf("pump_sim: name_open(%s): %s\n", service, strerror(errno));
    }
    if (pthread_create(&thread, NULL, sender, NULL) != 0) {
        fprintf(stderr, "pump_sim: cannot start the sender thread\n");
        return 1;
    }
    if (dash != NULL) {
        dash_coid = open_name(dash);
        if (dash_coid == -1) {
            printf("pump_sim: name_open(%s): %s; no telemetry\n", dash, strerror(errno));
        }
    }

    dose_init(&oracle);
    pump_init(&p);
    (void)clock_gettime(CLOCK_MONOTONIC, &next);
    for (;;) {
        dose_req_t req = { DOSE_MSG_TYPE, DOSE_OP_STEP, p.tick + 1, flow, 0 };
        dose_rep_t rep;
        dose_rep_t want;
        char why[64];
        int answered;
        int32_t rate = 0;
        int ended = 0;

        dose_step(&oracle, &req, &want);
        memset(&rep, 0, sizeof rep);
        answered = ask(&req, &rep, watchdog_ms, why, sizeof why);
        if (!answered) {
            /* Any error from the dose service: stop the pump, raise the alarm, and stay stopped. */
            alarm_tick = req.tick;
            printf("pump_sim: %s tick=%u ALARM: no answer from the dose service (%s); the pump is stopped and "
                   "stays stopped\n", service, (unsigned)req.tick, why);
            ended = 1;
            if (look_ms > 0) {
                /* -K: is the service there again? Only looked at. Nothing is sent, and the pump stays stopped. */
                int again = -1;

                for (unsigned waited = 0; again == -1 && waited < look_ms; waited += 10) {
                    struct timespec ts = { 0, 10000000L };

                    again = name_open(service, 0);
                    if (again == -1) {
                        (void)nanosleep(&ts, NULL);
                    }
                }
                printf("pump_sim: %s after the alarm: the dose service %s. The pump stays stopped and sends nothing: "
                       "the request of tick %u got no answer, the service may have counted its flow or not, and it "
                       "is not sent again. The pump has given %lld uL\n", service,
                       again != -1 ? "has its name again" : "has no name", (unsigned)req.tick, (long long)p.delivered_ul);
                if (again != -1) {
                    (void)name_close(again);
                }
            }
        } else {
            if (memcmp(&rep, &want, sizeof rep) != 0 && wrong++ < WRONG_SHOWN) {
                printf("pump_sim: %s tick=%u wrong answer: rate_ul=%d phase=%d tick=%u; the oracle says rate_ul=%d "
                       "phase=%d\n", service, (unsigned)req.tick, rep.rate_ul, rep.phase, (unsigned)rep.tick,
                       want.rate_ul, want.phase);
            }
            phase = rep.phase;
            if (rep.phase == DOSE_PHASE_DONE && rep.rate_ul == 0) {
                finished = 1;
                ended = 1;
            } else {
                rate = rep.rate_ul < 0 ? 0 : rep.rate_ul > PUMP_MAX_RATE_UL ? PUMP_MAX_RATE_UL : rep.rate_ul;
                flow = pump_step(&p, rate, seed);
                hash = pump_hash(hash, &p, rep.rate_ul);
                if (pump_capped(p.delivered_ul)) {
                    printf("pump_sim: %s tick=%u the simulation's cap: the pump has given %lld uL, %d times the "
                           "prescription, and its service has not stopped it; the run is ended here\n", service,
                           (unsigned)p.tick, (long long)p.delivered_ul, PUMP_CAP_TIMES);
                    ended = 1;
                } else {
                    ended = p.tick >= PUMP_MAX_TICKS;
                }
            }
        }

        if (dash_coid != -1) {
            pdash_msg_t m;

            memset(&m, 0, sizeof m);
            m.type = PDASH_MSG_TYPE;
            m.index = (uint16_t)index;
            m.tick = req.tick;
            m.delivered_ul = (int32_t)p.delivered_ul;
            m.rate_ul = rate;
            m.max_rate_ul = p.max_rate_ul;
            m.wrong = wrong;
            m.refused = alarm_tick != 0;
            m.alarm_tick = alarm_tick;
            m.outcome = ended ? pump_outcome(p.delivered_ul, p.max_rate_ul, alarm_tick != 0) : PUMP_RUNNING;
            m.phase = phase;
            if (MsgSend(dash_coid, &m, sizeof m, NULL, 0) == -1) {
                dash_coid = -1; /* the dash has gone; run on without it */
            }
        }
        if (ended) {
            break;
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
    printf("pump_sim: service=%s seed=%" PRIu64 " outcome=%s ticks=%u delivered_ul=%lld prescribed_ul=%d "
           "max_rate_ul=%d wrong=%u refused=%u alarm_tick=%u finished=%d capped=%d hash=%016" PRIx64 "\n",
           service, seed, pump_outcome_name(pump_outcome(p.delivered_ul, p.max_rate_ul, alarm_tick != 0)),
           (unsigned)p.tick, (long long)p.delivered_ul, PUMP_RX_VOLUME_UL, (int)p.max_rate_ul, wrong,
           (unsigned)(alarm_tick != 0), (unsigned)alarm_tick, finished, pump_capped(p.delivered_ul), hash);
    /* A sending thread that is still waiting for an answer is not waited for. */
    _exit(0);
}
