/*
 * tmr_timing added [-w <warm-up pairs>] [-r] <proxied name> <direct name> <pairs>
 * tmr_timing fault [-i <poll us>] [-s <settle requests>] [-j <jitter ms>] [-S <seed>] [-r] [-c] <group> <faults>
 *
 * Timings of this project's own software, taken from outside it (TIMING.md). The program is a client of
 * the counter service (demo/counter/counter.h) and a reader of the proxy's status device; it changes
 * nothing in the proxy, the library or the service. Every time is read with clock_gettime(CLOCK_MONOTONIC).
 *
 * added  The time tmr_proxy adds to one request. One thread sends ADD requests alternately to <proxied
 *        name>, a tmr_proxy with three counter_svc replicas, and to <direct name>, one counter_svc -B running
 *        alone: A, B, A, B... Pair i is the i-th request of each, and its difference is the round trip of
 *        A_i less the round trip of B_i, so that whatever drifts on the machine strikes both halves of a
 *        pair alike. The first <warm-up pairs> (default 1000) are sent and checked but not counted.
 *        Printed: the number of pairs and the median, 99th percentile, maximum and minimum of the
 *        differences, and how many were below zero. Only differences are printed; the round trips
 *        themselves stay in this program's memory.
 *
 * fault  The time from a replica fault to its rejoin, and how long the client is held meanwhile. A load
 *        thread sends ADD requests to <group> back to back, from one connection, and keeps the start and
 *        end of each request. The main thread, <faults> times: waits until the group is TRIPLEX, all three
 *        slots HEALTHY and no resync is going on, and the load has had <settle> requests (default 400)
 *        answered since the last rejoin, then a pseudo-random 0 to <jitter> ms (default 10) more, so that
 *        the kill does not land at one fixed point of a request; reads the pid and generation of the
 *        next slot (0, 1, 2, 0, ...) from the status device; takes t0 and sends SIGKILL to that pid; then
 *        reads the status device again and again, each read once at least <poll us> (default 250) have
 *        passed since the start of the one before, until the slot is HEALTHY with a higher generation. t1 is the end of the first read that shows it.
 *          rejoin  t1 - t0
 *          hold    the longest round trip among the load's requests whose time from send to reply
 *                  overlaps [t0, t1]: those in flight at any moment between the kill and the rejoin
 *          res     the end of the read that saw the rejoin less the start of the read before it, which
 *                  still did not: the rejoin happened inside that span, so rejoin is late by at most res
 *        Between two reads the thread calls sched_yield() while it waits, meant to give way to the programs
 *        it measures.
 *        And a check of the hold, a comparison only: the control of a fault is the longest round trip of
 *        as many load requests as overlapped [t0, t1], taken just before the kill, all of them sent after
 *        the last rejoin. "hold_above_control=<k> control_windows=<n>": of the n faults that had such a
 *        window, k had a hold longer than its control. Near n/2 means the hold cannot be told apart from
 *        the ordinary spread of round trips; near n, that it stands out. The controls are not printed.
 *        At the end the run is checked: every load request answered and correct, one resync completed per
 *        fault and none given up, no start failed, nothing refused and no request without a majority.
 *        A run that fails a check prints "valid=no" and exits 1.
 *
 * -r  also print every sample: "d <ns>" for each pair, "f ..." for each fault.
 * -c  (fault) for the author while the method is checked, not for publication: with -r, each "f" line also
 *     gives the number of load requests in the window, the control in nanoseconds (-1 if there was none),
 *     when the longest of them was sent, in microseconds after t0, and each change of the slot's state and the resync step the reads saw, with its time after t0 in
 *     microseconds.
 *
 * Before it measures, the program checks that successive clock reads advance in steps under 1 us, and
 * refuses to measure otherwise.
 *
 * Statistics: nearest rank. The p-th percentile of n sorted samples is the sample at rank ceil(p * n / 100);
 * the median is the 50th percentile.
 */
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "counter.h"

#define OPEN_WAIT_MS   5000u
#define RING           (1u << 17) /* requests of the load kept; a fault window must hold fewer */
#define STATUS_MAX     8192u
#define REJOIN_LIMIT_S 20u
#define SETTLE_LIMIT_S 20u

static uint64_t now_ns(void)
{
    struct timespec ts;

    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

static void sleep_us(unsigned long us)
{
    struct timespec ts = { .tv_sec = (time_t)(us / 1000000u), .tv_nsec = (long)(us % 1000000u) * 1000L };

    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

/* The smallest step by which the clock advanced, over 20,000 reads in a row, is under 1 us. */
static int clock_fine(void)
{
    uint64_t prev = now_ns();
    uint64_t least = UINT64_MAX;

    for (int i = 0; i < 20000; i++) {
        uint64_t t = now_ns();

        if (t > prev && t - prev < least) {
            least = t - prev;
        }
        prev = t;
    }
    return least < 1000u;
}

static int cmp_i64(const void *a, const void *b)
{
    int64_t x = *(const int64_t *)a;
    int64_t y = *(const int64_t *)b;

    return (x > y) - (x < y);
}

/* The p-th percentile (nearest rank) of n sorted samples. */
static int64_t rank_of(const int64_t *v, size_t n, unsigned p)
{
    size_t r = (n * p + 99u) / 100u;

    return v[r == 0 ? 0 : r - 1u];
}

static int open_name(const char *name)
{
    for (unsigned waited = 0; waited < OPEN_WAIT_MS; waited += 10) {
        int coid = name_open(name, 0);

        if (coid != -1 || errno != ENOENT) {
            return coid;
        }
        sleep_us(10000);
    }
    errno = ENOENT;
    return -1;
}

/* One request. Returns 0 and the reply's total, or -1 with errno. */
static int request(int coid, uint16_t op, uint64_t delta, uint64_t *total)
{
    counter_req_t req;
    counter_rep_t rep;

    memset(&req, 0, sizeof req);
    req.type = COUNTER_MSG_TYPE;
    req.op = op;
    req.delta = delta;
    rep.total = 0;
    if (MsgSend(coid, &req, sizeof req, &rep, sizeof rep) != EOK) {
        return -1;
    }
    *total = rep.total;
    return 0;
}

static uint64_t delta_for(unsigned long i)
{
    return (uint64_t)(i % 97u) + 1u;
}

/* ---- added ---- */

static int run_added(const char *a_name, const char *b_name, unsigned long pairs, unsigned long warm, int raw)
{
    int a = open_name(a_name);
    int b = open_name(b_name);
    uint64_t ta, tb;
    int64_t *d;
    unsigned long wrong = 0;
    unsigned long errors = 0;
    unsigned long negative = 0;

    if (a == -1 || b == -1) {
        printf("tmr_timing: cannot open %s or %s: %s\n", a_name, b_name, strerror(errno));
        return 1;
    }
    d = malloc(pairs * sizeof *d);
    if (d == NULL || pairs == 0) {
        printf("tmr_timing: no room for %lu pairs\n", pairs);
        return 1;
    }
    if (request(a, COUNTER_OP_GET, 0, &ta) != 0 || request(b, COUNTER_OP_GET, 0, &tb) != 0) {
        printf("tmr_timing: cannot read the totals: %s\n", strerror(errno));
        return 1;
    }
    for (unsigned long i = 0; i < warm + pairs; i++) {
        uint64_t delta = delta_for(i);
        uint64_t got_a = 0;
        uint64_t got_b = 0;
        uint64_t s0, s1, s2, s3;
        int ra, rb;

        s0 = now_ns();
        ra = request(a, COUNTER_OP_ADD, delta, &got_a);
        s1 = now_ns();
        s2 = now_ns();
        rb = request(b, COUNTER_OP_ADD, delta, &got_b);
        s3 = now_ns();
        ta += delta;
        tb += delta;
        errors += (unsigned long)(ra != 0) + (unsigned long)(rb != 0);
        wrong += (unsigned long)(ra == 0 && got_a != ta) + (unsigned long)(rb == 0 && got_b != tb);
        if (i >= warm) {
            d[i - warm] = (int64_t)(s1 - s0) - (int64_t)(s3 - s2);
        }
    }
    if (raw) {
        for (unsigned long i = 0; i < pairs; i++) {
            printf("d %" PRId64 "\n", d[i]);
        }
    }
    for (unsigned long i = 0; i < pairs; i++) {
        negative += (unsigned long)(d[i] < 0);
    }
    qsort(d, pairs, sizeof *d, cmp_i64);
    printf("added pairs=%lu warmup=%lu median_ns=%" PRId64 " p99_ns=%" PRId64 " max_ns=%" PRId64 " min_ns=%" PRId64
           " negative=%lu errors=%lu wrong=%lu valid=%s\n",
           pairs, warm, rank_of(d, pairs, 50), rank_of(d, pairs, 99), d[pairs - 1u], d[0], negative, errors, wrong,
           errors == 0 && wrong == 0 ? "yes" : "no");
    free(d);
    (void)name_close(a);
    (void)name_close(b);
    return errors == 0 && wrong == 0 ? 0 : 1;
}

/* ---- fault ---- */

struct span {
    uint64_t start;
    uint64_t end;
};

static struct span ring[RING];
static atomic_ulong done;      /* load requests answered (or failed) so far; ring[i % RING] for i < done is valid */
static atomic_int load_stop;
static unsigned long load_errors;
static unsigned long load_wrong;
static int load_coid = -1;

static void *load_main(void *arg)
{
    uint64_t expected;
    unsigned long n = 0;

    (void)arg;
    if (request(load_coid, COUNTER_OP_GET, 0, &expected) != 0) {
        load_errors++;
        atomic_store(&load_stop, 2);
        return NULL;
    }
    while (!atomic_load(&load_stop)) {
        uint64_t delta = delta_for(n);
        uint64_t got = 0;
        uint64_t s = now_ns();
        int rc = request(load_coid, COUNTER_OP_ADD, delta, &got);
        uint64_t e = now_ns();

        expected += delta;
        if (rc != 0) {
            load_errors++;
        } else if (got != expected) {
            load_wrong++;
            expected = got;
        }
        ring[n % RING].start = s;
        ring[n % RING].end = e;
        n++;
        atomic_store_explicit(&done, n, memory_order_release);
    }
    return NULL;
}

/* One picture of the status device: the lines this program needs. */
struct pic {
    char mode[24];
    char step[24];
    char state[3][24];
    unsigned long gen[3];
    long pid[3];
    unsigned long long resyncs_completed, resyncs_aborted, starts_failed, no_majority, refused, received, voted;
};

static void copy_word(char *dst, size_t cap, const char *src)
{
    size_t n = 0;

    while (src[n] != '\0' && src[n] != '\n' && n + 1u < cap) {
        dst[n] = src[n];
        n++;
    }
    dst[n] = '\0';
}

static int read_pic(int fd, struct pic *p)
{
    static char buf[STATUS_MAX];
    ssize_t len;
    char *line;

    if (lseek(fd, 0, SEEK_SET) == -1) {
        return -1;
    }
    len = read(fd, buf, sizeof buf - 1u);
    if (len <= 0) {
        return -1;
    }
    buf[len] = '\0';
    memset(p, 0, sizeof *p);
    for (line = buf; line != NULL && *line != '\0'; line = strchr(line, '\n'), line = line != NULL ? line + 1 : NULL) {
        char *eq = strchr(line, '=');
        size_t k;

        if (eq == NULL) {
            break;
        }
        k = (size_t)(eq - line);
        if (k == 4 && strncmp(line, "mode", 4) == 0) {
            copy_word(p->mode, sizeof p->mode, eq + 1);
        } else if (k == 11 && strncmp(line, "resync_step", 11) == 0) {
            copy_word(p->step, sizeof p->step, eq + 1);
        } else if (k == 17 && strncmp(line, "resyncs_completed", 17) == 0) {
            p->resyncs_completed = strtoull(eq + 1, NULL, 10);
        } else if (k == 15 && strncmp(line, "resyncs_aborted", 15) == 0) {
            p->resyncs_aborted = strtoull(eq + 1, NULL, 10);
        } else if (k == 13 && strncmp(line, "starts_failed", 13) == 0) {
            p->starts_failed = strtoull(eq + 1, NULL, 10);
        } else if (k == 11 && strncmp(line, "no_majority", 11) == 0) {
            p->no_majority = strtoull(eq + 1, NULL, 10);
        } else if (k == 7 && strncmp(line, "refused", 7) == 0) {
            p->refused = strtoull(eq + 1, NULL, 10);
        } else if (k == 8 && strncmp(line, "received", 8) == 0) {
            p->received = strtoull(eq + 1, NULL, 10);
        } else if (k == 5 && strncmp(line, "voted", 5) == 0) {
            p->voted = strtoull(eq + 1, NULL, 10);
        } else if (k > 10 && strncmp(line, "replica.", 8) == 0 && line[8] >= '0' && line[8] <= '2' && line[9] == '.') {
            int s = line[8] - '0';
            const char *what = line + 10;
            size_t wl = k - 10u;

            if (wl == 5 && strncmp(what, "state", 5) == 0) {
                copy_word(p->state[s], sizeof p->state[s], eq + 1);
            } else if (wl == 3 && strncmp(what, "gen", 3) == 0) {
                p->gen[s] = strtoul(eq + 1, NULL, 10);
            } else if (wl == 3 && strncmp(what, "pid", 3) == 0) {
                p->pid[s] = strtol(eq + 1, NULL, 10);
            }
        }
    }
    return 0;
}

static int settled(const struct pic *p)
{
    return strcmp(p->mode, "TRIPLEX") == 0 && strcmp(p->step, "idle") == 0 && strcmp(p->state[0], "HEALTHY") == 0
           && strcmp(p->state[1], "HEALTHY") == 0 && strcmp(p->state[2], "HEALTHY") == 0;
}

/* A small fixed pseudo-random sequence (xorshift64), so that a run can be repeated. */
static uint64_t rng_state;

static uint64_t rng_next(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return rng_state;
}

struct fault_sample {
    int64_t rejoin, hold, res;
};

static void summary(const char *what, int64_t *v, size_t n)
{
    qsort(v, n, sizeof *v, cmp_i64);
    printf(" %s_median_ns=%" PRId64 " %s_p99_ns=%" PRId64 " %s_max_ns=%" PRId64, what, rank_of(v, n, 50), what,
           rank_of(v, n, 99), what, v[n - 1u]);
}

static int run_fault(const char *group, unsigned long faults, unsigned long poll_us, unsigned long settle,
                     unsigned long jitter_ms, int raw, int diag)
{
    char path[128];
    struct pic p0, p;
    struct fault_sample *fs;
    int64_t *v;
    pthread_t load;
    unsigned long at_rejoin = 0;
    unsigned long gen_skips = 0;
    uint64_t poll_ns = (uint64_t)poll_us * 1000u;
    uint64_t last_t1 = 0;
    unsigned long control_windows = 0;
    unsigned long above_control = 0;
    int fd;
    int valid = 1;

    snprintf(path, sizeof path, "/dev/tmr/%s/status", group);
    fd = open(path, O_RDONLY);
    if (fd == -1 || read_pic(fd, &p0) != 0) {
        printf("tmr_timing: cannot read %s: %s\n", path, strerror(errno));
        return 1;
    }
    p = p0;
    fs = calloc(faults, sizeof *fs);
    v = calloc(faults, sizeof *v);
    load_coid = open_name(group);
    if (fs == NULL || v == NULL || faults == 0 || load_coid == -1) {
        printf("tmr_timing: cannot start: %s\n", strerror(errno));
        return 1;
    }
    if (pthread_create(&load, NULL, load_main, NULL) != 0) {
        printf("tmr_timing: cannot start the load thread\n");
        return 1;
    }
    while (atomic_load(&done) < 1000u && atomic_load(&load_stop) == 0) {
        sleep_us(1000);
    }

    for (unsigned long f = 0; f < faults && valid; f++) {
        int slot = (int)(f % 3u);
        unsigned long gen0;
        unsigned long d0, dd;
        unsigned long inflight = 0;
        unsigned long polls = 0;
        uint64_t t0, t1 = 0, before_prev, hold = 0, waited0, held_start = 0;
        char seen[600] = "";
        char last[64] = "";
        size_t seen_len = 0;
        long pid;

        /* Settle: the group whole and quiet, the load well under way again, then a little more. */
        waited0 = now_ns();
        for (;;) {
            if (read_pic(fd, &p) == 0 && settled(&p) && atomic_load(&done) >= at_rejoin + settle) {
                break;
            }
            if (now_ns() - waited0 > (uint64_t)SETTLE_LIMIT_S * 1000000000u || atomic_load(&load_stop) != 0) {
                printf("tmr_timing: fault %lu: the group did not settle (mode=%s step=%s %s %s %s)\n", f, p.mode, p.step,
                       p.state[0], p.state[1], p.state[2]);
                valid = 0;
                break;
            }
            sleep_us(2000);
        }
        if (!valid) {
            break;
        }
        if (jitter_ms > 0) {
            sleep_us((unsigned long)(rng_next() % (jitter_ms * 1000u + 1u)));
        }
        if (read_pic(fd, &p) != 0 || !settled(&p) || p.pid[slot] <= 0) {
            f--; /* changed in the meantime: settle again */
            continue;
        }
        pid = p.pid[slot];
        gen0 = p.gen[slot];

        d0 = atomic_load_explicit(&done, memory_order_acquire);
        t0 = now_ns();
        if (kill((pid_t)pid, SIGKILL) == -1) {
            printf("tmr_timing: fault %lu: kill(%ld): %s\n", f, pid, strerror(errno));
            valid = 0;
            break;
        }
        before_prev = t0; /* at t0 the slot had not rejoined */
        for (;;) {
            uint64_t tb = now_ns();
            uint64_t ta;
            int rc = read_pic(fd, &p);

            ta = now_ns();
            polls++;
            if (diag && rc == 0) {
                char key[64];

                snprintf(key, sizeof key, "%s/%s", p.state[slot], p.step);
                if (strcmp(key, last) != 0 && seen_len + 40u < sizeof seen) {
                    int w = snprintf(seen + seen_len, sizeof seen - seen_len, "%s%s@%llu", seen_len ? "," : "", key,
                                     (unsigned long long)((ta - t0) / 1000u));

                    seen_len += w > 0 ? (size_t)w : 0u;
                    memcpy(last, key, sizeof last);
                }
            }
            if (rc == 0 && strcmp(p.state[slot], "HEALTHY") == 0 && p.gen[slot] > gen0) {
                t1 = ta;
                fs[f].res = (int64_t)(ta - before_prev);
                gen_skips += (unsigned long)(p.gen[slot] != gen0 + 1u);
                break;
            }
            before_prev = tb;
            if (ta - t0 > (uint64_t)REJOIN_LIMIT_S * 1000000000u) {
                printf("tmr_timing: fault %lu: slot %d not back after %u s (state=%s gen=%lu)\n", f, slot, REJOIN_LIMIT_S,
                       p.state[slot], p.gen[slot]);
                valid = 0;
                break;
            }
            while (now_ns() < tb + poll_ns) {
                (void)sched_yield();
            }
        }
        if (!valid) {
            break;
        }
        fs[f].rejoin = (int64_t)(t1 - t0);

        /* Wait for a load request that started after t1: every request that overlaps [t0, t1] has then ended. */
        for (;;) {
            dd = atomic_load_explicit(&done, memory_order_acquire);
            if (dd > d0 && ring[(dd - 1u) % RING].start > t1) {
                break;
            }
            if (atomic_load(&load_stop) != 0) {
                valid = 0;
                break;
            }
            sleep_us(200);
        }
        if (!valid || dd - (d0 > 0 ? d0 - 1u : 0) >= RING) {
            printf("tmr_timing: fault %lu: the load's requests in the window could not be read\n", f);
            valid = 0;
            break;
        }
        for (unsigned long i = d0 > 0 ? d0 - 1u : 0; i < dd; i++) {
            const struct span *s = &ring[i % RING];

            if (s->start < t1 && s->end > t0) {
                inflight++;
                if (s->end - s->start > hold) {
                    hold = s->end - s->start;
                    held_start = s->start;
                }
            }
        }
        fs[f].hold = (int64_t)hold;
        at_rejoin = (unsigned long)dd;
        /* The control: as many requests, ending with the last but one that ended before t0. */
        {
            int64_t control = -1;

            if (d0 > inflight + 1u && ring[(d0 - 1u - inflight) % RING].start > last_t1) {
                control = 0;
                for (unsigned long i = d0 - 1u - inflight; i < d0 - 1u; i++) {
                    const struct span *s = &ring[i % RING];

                    control = (int64_t)(s->end - s->start) > control ? (int64_t)(s->end - s->start) : control;
                }
                control_windows++;
                above_control += (unsigned long)(fs[f].hold > control);
            }
            if (raw && diag) {
                printf("f %lu slot=%d gen=%lu->%lu rejoin_ns=%" PRId64 " hold_ns=%" PRId64 " res_ns=%" PRId64
                       " polls=%lu requests_in_window=%lu control_ns=%" PRId64 " held_from_us=%lld seen=%s\n",
                       f + 1u, slot, gen0, p.gen[slot], fs[f].rejoin, fs[f].hold, fs[f].res, polls, inflight, control,
                       ((long long)held_start - (long long)t0) / 1000, seen);
            } else if (raw) {
                printf("f %lu slot=%d gen=%lu->%lu rejoin_ns=%" PRId64 " hold_ns=%" PRId64 " res_ns=%" PRId64
                       " polls=%lu\n",
                       f + 1u, slot, gen0, p.gen[slot], fs[f].rejoin, fs[f].hold, fs[f].res, polls);
            }
        }
        last_t1 = t1;
    }

    atomic_store(&load_stop, 1);
    (void)pthread_join(load, NULL);
    sleep_us(100000);
    if (read_pic(fd, &p) != 0) {
        printf("tmr_timing: cannot read %s at the end\n", path);
        valid = 0;
    }
    {
        unsigned long long resyncs = p.resyncs_completed - p0.resyncs_completed;
        int ok = valid && load_errors == 0 && load_wrong == 0 && resyncs == faults
                 && p.resyncs_aborted == p0.resyncs_aborted && p.starts_failed == p0.starts_failed
                 && p.no_majority == p0.no_majority && p.refused == p0.refused && p.received == p.voted;

        printf("fault faults=%lu poll_us=%lu settle=%lu jitter_ms=%lu load_requests=%lu load_errors=%lu load_wrong=%lu "
               "resyncs_completed=%llu resyncs_aborted=%llu starts_failed=%llu no_majority=%llu refused=%llu "
               "received=%llu voted=%llu gen_skips=%lu hold_above_control=%lu control_windows=%lu",
               faults, poll_us, settle, jitter_ms, (unsigned long)atomic_load(&done), load_errors, load_wrong, resyncs,
               p.resyncs_aborted - p0.resyncs_aborted, p.starts_failed - p0.starts_failed,
               p.no_majority - p0.no_majority, p.refused - p0.refused, p.received, p.voted, gen_skips,
               above_control, control_windows);
        if (valid) {
            for (unsigned long f = 0; f < faults; f++) {
                v[f] = fs[f].rejoin;
            }
            summary("rejoin", v, faults);
            for (unsigned long f = 0; f < faults; f++) {
                v[f] = fs[f].hold;
            }
            summary("hold", v, faults);
            for (unsigned long f = 0; f < faults; f++) {
                v[f] = fs[f].res;
            }
            summary("res", v, faults);
        }
        printf(" valid=%s\n", ok ? "yes" : "no");
        free(fs);
        free(v);
        (void)close(fd);
        (void)name_close(load_coid);
        return ok ? 0 : 1;
    }
}

static void usage(void)
{
    fprintf(stderr, "usage: tmr_timing added [-w <warm-up pairs>] [-r] <proxied name> <direct name> <pairs>\n"
                    "       tmr_timing fault [-i <poll us>] [-s <settle requests>] [-j <jitter ms>] [-S <seed>] [-r] [-c] <group> <faults>\n");
}

int main(int argc, char **argv)
{
    unsigned long warm = 1000;
    unsigned long poll_us = 250;
    unsigned long settle = 400;
    unsigned long jitter_ms = 10;
    int raw = 0;
    int diag = 0;
    int opt;
    const char *mode;

    if (argc < 2) {
        usage();
        return 2;
    }
    mode = argv[1];
    rng_state = 0x9E3779B97F4A7C15ull;
    optind = 2;
    while ((opt = getopt(argc, argv, "w:i:s:j:S:rc")) != -1) {
        switch (opt) {
        case 'w':
            warm = strtoul(optarg, NULL, 10);
            break;
        case 'i':
            poll_us = strtoul(optarg, NULL, 10);
            break;
        case 's':
            settle = strtoul(optarg, NULL, 10);
            break;
        case 'j':
            jitter_ms = strtoul(optarg, NULL, 10);
            break;
        case 'S':
            rng_state = strtoull(optarg, NULL, 10) | 1u;
            break;
        case 'r':
            raw = 1;
            break;
        case 'c':
            diag = 1;
            break;
        default:
            usage();
            return 2;
        }
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!clock_fine()) {
        printf("tmr_timing: successive clock reads do not advance in steps under 1 us; nothing measured\n");
        return 1;
    }
    if (strcmp(mode, "added") == 0 && argc - optind == 3) {
        return run_added(argv[optind], argv[optind + 1], strtoul(argv[optind + 2], NULL, 10), warm, raw);
    }
    if (strcmp(mode, "fault") == 0 && argc - optind == 2) {
        return run_fault(argv[optind], strtoul(argv[optind + 1], NULL, 10), poll_us, settle, jitter_ms, raw, diag);
    }
    usage();
    return 2;
}
