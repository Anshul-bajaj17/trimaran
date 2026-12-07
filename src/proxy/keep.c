/*
 * tmr_proxy -k <record>: a proxy that is started again takes the state back from the replicas the proxy
 * before it left. PLAN.md 13.13; the build as made is 13.13.11. Tests S30, S31 and S32.
 *
 * Without -k nothing in this file runs: every function that the rest of the proxy calls returns at its
 * first line.
 *
 * What is here:
 *   the record        a file of root's, opened while the proxy is still root (keep_open) and written
 *                     through that descriptor afterwards. It says what the group is (src/core/record.h)
 *   the lock          the name tmr-proxy.<service>: one proxy for a group at a time
 *   the start         what the record says decides what the proxy does (src/core/takeover.c, tk_start)
 *   the read          each replica that held the state is asked for a digest and for the state, by a
 *                     thread of its own, because a replica that hangs must not hold the proxy
 *   the verdict       the state two of them agree on (tk_vote), or SAFE_STOP
 *   the install       three new replicas are started by the path every start takes; each is given the
 *                     state and must give it back, byte for byte, before it is promoted
 *   the gate          before the service name is attached: the record is committed, and only then are
 *                     the old replicas stopped
 *   the latch         SAFE_STOP is written to the record before the first request is refused, and a
 *                     proxy that finds it begins in SAFE_STOP
 *
 * A process is stopped only if it is the one the record names: the pid of the connection to the replica's
 * name must be the pid in the record. One that cannot be checked is left alone, and the log says so.
 *
 * The record is changed by the voter, and once by whichever thread ends the proxy with a fatal error; a
 * mutex guards it. Everything else here runs in the voter thread, or in main() before there is a voter.
 */
#include "proxy.h"

#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <secpol/secpol.h>
#include <sys/dispatch.h>
#include <sys/stat.h>

#include "digest.h"
#include "record.h"
#include "takeover.h"

static void sleep_ms(unsigned ms);

#define KS_NONE   0 /* a new replica: nothing is waited for */
#define KS_SET    1 /* it has been sent the state */
#define KS_VERIFY 2 /* it has been asked to give the state back */
#define KS_DONE   3 /* it gave back what it was given */

#define POLL_MS 10u

/* A process the record named when this proxy started. */
typedef struct {
    int      slot;
    uint32_t gen;
    pid_t    pid;
    bool     holder;   /* it held the state: it is asked for it */
    bool     verified; /* the connection to its name led to this pid */
    bool     stopped;  /* SIGKILL was sent to it */
} listed_t;

/* What one thread finds out about one listed process. Never freed: a thread that hangs still owns it. */
typedef struct {
    listed_t       *who;
    bool            want_state; /* ask for DIGEST and GET_STATE; otherwise only look whose name it is */
    char            name[TMR_NAME_MAX];
    pthread_mutex_t mtx;
    pthread_cond_t  cv;
    bool            done;
    bool            is_pid;     /* the name led to the pid of the record */
    const char     *kind;       /* NULL: it answered; otherwise why it counts as absent */
    pid_t           other;      /* kind other_pid: the pid the name led to */
    uint64_t        digest;
    long            len;
    uint8_t        *state;
} look_t;

static struct {
    bool            on;
    const char     *path;
    int             fd;
    pthread_mutex_t mtx;      /* guards rec, next_copy and the file */
    tk_record_t     rec;
    unsigned        next_copy;
    bool            broken;   /* the record could not be written: the proxy is ending for it */
    bool            latched_at_start; /* this proxy began in SAFE_STOP and has not been reset */
    bool            pending;  /* a take-over: the new replicas are given the state before the group serves */
    int             step[TMR_SLOTS];
    listed_t        listed[2 * TMR_SLOTS];
    int             nlisted;
    const uint8_t  *state;    /* the state that is taken over */
    size_t          len;
    uint64_t        digest;
    uint64_t        takeovers;
    const char     *service;  /* the service this proxy was started for */
    bool            test_hooks; /* -X: this file's three variables of the tests are acted on */
    const char     *die;      /* TMR_TEST_TAKEOVER_DIE */
    uint64_t        die_request; /* request:<n>:<slots>: n, and the slots as a mask */
    unsigned        die_slots;
    uint64_t        die_seq;  /* the sequence number that request was given; 0: not seen yet */
    uint64_t        die_pulse; /* pulse:<n>[:<errno>]: a worker's pulse to the voter fails once n requests were received */
    int             die_pulse_err; /* with this error; ENXIO if none is given */
    unsigned        put_ms;   /* TMR_TEST_KEEP_PUT_MS: every write of the record takes this much longer */
} k = { .fd = -1 };

bool keep_on(void)
{
    return k.on;
}

/* ---- the test hook ---- */

static void die_at(const char *step)
{
    if (k.die != NULL && strcmp(k.die, step) == 0) {
        tmr_log("keep: test: dying at %s", step);
        (void)fflush(stdout);
        (void)kill(getpid(), SIGKILL);
        for (;;) {
            (void)pause();
        }
    }
}

unsigned keep_test_slots(uint64_t received, uint64_t seq, unsigned set)
{
    if (!k.on || k.die_request == 0 || received != k.die_request) {
        return set;
    }
    k.die_seq = seq;
    return set & k.die_slots;
}

void keep_test_released(uint64_t seq, unsigned handed, unsigned released)
{
    if (k.on && k.die_seq != 0 && seq == k.die_seq && released == handed) {
        die_at(k.die);
    }
}

/*
 * The test hook "pulse:<n>[:<errno>]": the error with which a worker's pulse to the voter is to be taken for
 * failed; 0 for no failure. The group serves and has received n requests.
 */
int keep_test_pulse_fails(void)
{
    if (!k.on || k.die_pulse == 0 || !g.serving || g.stats.received < k.die_pulse) {
        return 0;
    }
    tmr_log("keep: test: the pulse to the voter fails");
    return k.die_pulse_err;
}

/* The test hook "refusal": the instant after the latch for "no majority" and before the refusal is sent. */
void keep_test_refusal(void)
{
    if (k.on) {
        die_at("refusal");
    }
}

/* ---- the record ---- */

static bool put(void) /* k.mtx is held */
{
    char buf[TK_RECORD_COPY];

    if (k.broken) {
        return true; /* said once already */
    }
    k.rec.seq++;
    (void)tk_record_encode(&k.rec, buf);
    if (k.put_ms != 0) {
        sleep_ms(k.put_ms); /* test hook: every write of the record takes put_ms longer */
    }
    if (pwrite(k.fd, buf, sizeof buf, (off_t)(k.next_copy * TK_RECORD_COPY)) != (ssize_t)sizeof buf || fsync(k.fd) == -1) {
        k.broken = true;
        return false;
    }
    k.next_copy ^= 1u;
    return true;
}

/* Ends a change of the record that began with pthread_mutex_lock(&k.mtx): writes it and lets go. */
static void written(void)
{
    int err;
    bool ok = put();

    err = errno;
    (void)pthread_mutex_unlock(&k.mtx);
    if (!ok) {
        /* Nothing the record says can be relied on from here. The replicas are stopped and the proxy ends. */
        tmr_fatal("keep: the record %s cannot be written: %s", k.path, strerror(err));
    }
}

static void refuse(const char *fmt, const char *a, const char *b) __attribute__((noreturn));
static void refuse(const char *fmt, const char *a, const char *b)
{
    fputs("tmr_proxy: fatal: -k ", stderr);
    fprintf(stderr, fmt, a, b);
    fputc('\n', stderr);
    exit(1);
}

/*
 * Called from main() while the proxy is still what it was started as, before tmr_drop_root(). Opens the
 * record and makes it if there is none. It is not read here: keep_begin() reads it, with the lock held. Every
 * refusal ends the proxy with nothing changed.
 */
void keep_open(const char *path, const char *service, bool test_hooks)
{
    static char dir_buf[PATH_MAX + 1];
    struct stat st;
    uint32_t policy = 0;
    const char *hook = test_hooks ? getenv("TMR_TEST_TAKEOVER_DIE") : NULL;

    if (geteuid() != 0) {
        refuse("needs a start as root: the record is root's file, and it is opened before root is given up%s%s", "", "");
    }
    if (secpol_get_policy_id(&policy) != 0 || policy == SECPOL_POLICY_ID_NO_POLICY) {
        refuse("needs the security policy (image/tmr.secpol): without it the sender of a message has no type, and a "
               "replica could not tell the proxy after a restart from any other process%s%s", "", "");
    }
    if (!tk_service_ok(service)) {
        refuse("%s: the record names its service, and cannot name this one: at most 96 characters, each a letter, a "
               "digit or one of . _ / -%s", service, "");
    }
    if (strlen(path) >= sizeof dir_buf) {
        refuse("%.60s...: the path of the record is too long%s", path, "");
    }
    snprintf(dir_buf, sizeof dir_buf, "%s", path);
    if (stat(dirname(dir_buf), &st) == -1 || !S_ISDIR(st.st_mode) || st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH)) != 0) {
        refuse("%s: the directory of the record must be root's, and nobody else may write it%s", path, "");
    }
    if (lstat(path, &st) == 0
        && (!S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & (S_IRWXG | S_IRWXO)) != 0 || st.st_nlink != 1)) {
        refuse("%s: the record must be root's, a file with mode 0600%s", path, "");
    }
    k.fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (k.fd == -1) {
        refuse("%s: the record cannot be opened: %s", path, strerror(errno));
    }
    if (fstat(k.fd, &st) == -1 || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & (S_IRWXG | S_IRWXO)) != 0) {
        refuse("%s: the record must be root's, a file with mode 0600%s", path, "");
    }
    k.service = service;
    k.test_hooks = test_hooks;
    if (test_hooks && getenv("TMR_TEST_KEEP_PUT_MS") != NULL) {
        k.put_ms = (unsigned)strtoul(getenv("TMR_TEST_KEEP_PUT_MS"), NULL, 10);
    }
    k.path = path;
    k.on = true;
    (void)pthread_mutex_init(&k.mtx, NULL);
    if (hook != NULL && hook[0] != '\0') {
        unsigned long n = 0;
        char slots[8] = "";

        k.die = hook;
        if (sscanf(hook, "request:%lu:%7[0-2]", &n, slots) == 2) {
            k.die_request = n;
            for (const char *s = slots; *s != '\0'; s++) {
                k.die_slots |= 1u << (*s - '0');
            }
        }
        {
            int e = 0;
            int got = sscanf(hook, "pulse:%lu:%d", &n, &e);

            if (got >= 1) {
                k.die_pulse = n;
                k.die_pulse_err = got == 2 && e > 0 ? e : ENXIO;
            }
        }
    }
}

/* ---- looking at a process the record names ---- */

static void sleep_ms(unsigned ms)
{
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000u), .tv_nsec = (long)(ms % 1000u) * 1000000L };

    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

static bool exists(pid_t pid)
{
    return pid > 0 && (kill(pid, 0) == 0 || errno != ESRCH);
}

/* One control message with the request deadline on the send and on the wait for the answer. */
static long ask(int coid, unsigned op, void *reply, size_t size)
{
    struct tmr_ctl_hdr hdr = { (uint16_t)TMR_CTL_TYPE, (uint16_t)op, TMR_CTL_MAGIC, 0, 0 };
    uint64_t ns = (uint64_t)g.deadline_ms * 1000000u;

    (void)TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY, NULL, &ns, NULL);
    return MsgSend(coid, &hdr, sizeof hdr, reply, size);
}

static void *look_main(void *arg)
{
    look_t *l = arg;
    struct _server_info info;
    const char *kind = NULL;
    uint64_t digest = 0;
    pid_t other = 0;
    bool is_pid = false;
    long len = 0;
    int coid = name_open(l->name, 0);

    if (coid == -1) {
        kind = "no_name";
    } else {
        (void)fcntl(coid, F_SETFD, FD_CLOEXEC);
        int got = ConnectServerInfo(0, coid, &info);

        if (got != coid || info.pid != l->who->pid) {
            kind = "other_pid";
            other = got == coid ? info.pid : 0; /* our code reads info only when got is the coid it asked about */
        } else {
            is_pid = true;
        }
    }
    if (kind == NULL && l->want_state) {
        long rc = ask(coid, TMR_CTL_DIGEST, &digest, sizeof digest);

        if (rc != 0) {
            kind = rc == -1 && errno == ETIMEDOUT ? "no_answer" : "refused";
        } else {
            len = ask(coid, TMR_CTL_GET_STATE, l->state, TMR_STATE_MAX);
            if (len == -1) {
                kind = errno == ETIMEDOUT ? "no_answer" : "refused";
            } else if (len < 0 || (size_t)len > TMR_STATE_MAX || tmr_digest64(l->state, (size_t)len) != digest) {
                kind = "bad_state"; /* what it gave is not what it said it holds */
            }
        }
    }
    if (coid != -1) {
        (void)name_close(coid);
    }
    (void)pthread_mutex_lock(&l->mtx);
    if (!l->done) { /* the waiter has not given this look up: after that it reads the fields without the lock */
        l->kind = kind;
        l->is_pid = is_pid;
        l->other = other;
        l->digest = digest;
        l->len = len;
        l->done = true;
        (void)pthread_cond_signal(&l->cv);
    }
    (void)pthread_mutex_unlock(&l->mtx);
    return NULL;
}

/* Starts a thread that looks at one listed process. NULL if it could not be started. */
static look_t *look_start(listed_t *who, bool want_state)
{
    look_t *l = calloc(1, sizeof *l);
    pthread_condattr_t ca;
    pthread_attr_t ta;
    pthread_t t;

    if (l == NULL || (want_state && (l->state = malloc(TMR_STATE_MAX)) == NULL)) {
        tmr_fatal("out of memory");
    }
    l->who = who;
    l->want_state = want_state;
    tmr_replica_name(l->name, sizeof l->name, who->slot, who->gen);
    (void)pthread_mutex_init(&l->mtx, NULL);
    (void)pthread_condattr_init(&ca);
    (void)pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
    (void)pthread_cond_init(&l->cv, &ca);
    (void)pthread_condattr_destroy(&ca);
    (void)pthread_attr_init(&ta);
    (void)pthread_attr_setdetachstate(&ta, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&t, &ta, look_main, l) != 0) {
        l->done = true;
        l->kind = "no_answer";
    }
    (void)pthread_attr_destroy(&ta);
    return l;
}

/* Waits for a look until the time given (CLOCK_MONOTONIC, ns). A look that is not over counts as no answer. */
static void look_wait(look_t *l, uint64_t until_ns)
{
    struct timespec ts = { .tv_sec = (time_t)(until_ns / 1000000000u), .tv_nsec = (long)(until_ns % 1000000000u) };

    (void)pthread_mutex_lock(&l->mtx);
    while (!l->done) {
        if (pthread_cond_timedwait(&l->cv, &l->mtx, &ts) == ETIMEDOUT) {
            break;
        }
    }
    if (!l->done) {
        l->kind = "no_answer";
        l->done = true; /* the thread writes nothing after this (look_main); its bytes in l->state are not used */
        l->want_state = false;
    }
    l->who->verified = l->is_pid;
    (void)pthread_mutex_unlock(&l->mtx);
}

/*
 * Stops the listed processes that the mask picks (holders, the others, or both), each only if it is the
 * one the record names, and waits until they are gone. Blocks for the start deadline at most, twice.
 */
static void stop_listed(bool holders, bool others)
{
    look_t *looks[2 * TMR_SLOTS] = { NULL };
    uint64_t until = deadline_now() + (uint64_t)g.start_ms * 1000000u;
    bool waiting = true;

    for (int i = 0; i < k.nlisted; i++) {
        listed_t *p = &k.listed[i];

        if (p->stopped || !(p->holder ? holders : others) || p->pid <= 0 || !exists(p->pid)) {
            continue;
        }
        /* Also one that was checked at the read: that was seconds ago, so it is looked at again. */
        looks[i] = look_start(p, false);
    }
    for (int i = 0; i < k.nlisted; i++) {
        listed_t *p = &k.listed[i];

        if (looks[i] != NULL) {
            look_wait(looks[i], until);
            /* A replica that was started just before the proxy died may not have its name yet. */
            while (!p->verified && looks[i]->kind != NULL && strcmp(looks[i]->kind, "no_name") == 0 && exists(p->pid)
                   && deadline_now() < until) {
                sleep_ms(POLL_MS);
                looks[i] = look_start(p, false);
                look_wait(looks[i], until);
            }
        }
        if (p->stopped || !(p->holder ? holders : others) || p->pid <= 0 || !exists(p->pid)) {
            continue;
        }
        if (!p->verified) {
            const char *kind = looks[i] != NULL && looks[i]->kind != NULL ? looks[i]->kind : "no_answer";

            tmr_warn("takeover: slot=%d gen=%u pid=%d cannot be checked (%s); left alone", p->slot, (unsigned)p->gen,
                     (int)p->pid, kind);
            continue;
        }
        (void)kill(p->pid, SIGKILL);
        p->stopped = true;
        if (p->holder) {
            tmr_log("takeover: survivor slot=%d pid=%d stopped", p->slot, (int)p->pid);
        } else {
            tmr_log("takeover: leftover slot=%d gen=%u pid=%d stopped", p->slot, (unsigned)p->gen, (int)p->pid);
        }
    }
    until = deadline_now() + (uint64_t)g.start_ms * 1000000u;
    while (waiting && deadline_now() < until) {
        waiting = false;
        for (int i = 0; i < k.nlisted; i++) {
            waiting = waiting || (k.listed[i].stopped && exists(k.listed[i].pid));
        }
        if (waiting) {
            sleep_ms(POLL_MS);
        }
    }
    if (waiting) {
        tmr_warn("takeover: a process that was sent SIGKILL still exists after %u ms", g.start_ms);
    }
}

static void list(int slot, uint32_t gen, pid_t pid, bool holder)
{
    if (gen != 0 && pid > 0 && k.nlisted < 2 * TMR_SLOTS) {
        k.listed[k.nlisted++] = (listed_t){ .slot = slot, .gen = gen, .pid = pid, .holder = holder };
    }
}

/* ---- the latch ---- */

/*
 * Writes SAFE_STOP to the record, unless it is there. Called before the first request is refused for it.
 * From then on every proxy that is started for this group begins in SAFE_STOP, until an operator's reset.
 */
void keep_latch(const char *reason)
{
    if (!k.on) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    if (k.rec.phase == TK_SAFE_STOP) {
        (void)pthread_mutex_unlock(&k.mtx);
        return;
    }
    k.rec.phase = TK_SAFE_STOP;
    snprintf(k.rec.reason, sizeof k.rec.reason, "%s", reason);
    written();
    tmr_warn("keep: safe_stop latched reason=%s", reason);
}

/*
 * A worker's pulse to the voter failed with ENXIO, ESRCH or EBADF, which our code takes as the proxy's own
 * channel being gone. The proxy is ending, or cannot go on, and that is the fault -k is there for: nothing is written to the
 * record and no replica is stopped, so that the proxy that is started after this one finds the group as a
 * killed proxy leaves it and takes the state over. Returns without -k, and for an error that does not say so.
 */
void keep_abandon(const char *what, int err)
{
    /*
     * Only for those three errors, which our code takes to mean that the channel, the connection to it or
     * the process is gone. Any other (EAGAIN, say) it treats as an error of the proxy's own while it lives: the caller goes on to tmr_fatal(), which
     * latches SAFE_STOP, so that a failure that comes back after every take-over is stopped by the record,
     * whatever the launcher does.
     */
    if (!k.on || (err != ENXIO && err != ESRCH && err != EBADF)) {
        return;
    }
    tmr_warn("keep: %s: %s. This proxy's own channel is gone, so it ends as a killed proxy does: the record is "
             "left as it is and no replica is stopped; the proxy that is started after this one takes the state over",
             what, strerror(err));
    (void)fflush(stdout);
    _exit(1);
}

/* tmr_fatal(): the proxy ends by an error of its own while it serves. What its replicas hold is given up. */
void keep_on_fatal(void)
{
    bool latch;

    if (!k.on || k.broken) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    latch = k.rec.phase == TK_SERVING && g.serving;
    (void)pthread_mutex_unlock(&k.mtx);
    if (latch) {
        keep_latch("fatal");
    }
}

/* tmr_shutdown(0): an orderly end. The replicas have been stopped; there is nothing to take over. */
void keep_on_exit(void)
{
    if (!k.on || k.broken) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    if (k.rec.phase != TK_SERVING && k.rec.phase != TK_FORMING) {
        /* SAFE_STOP is not undone by a stop, and a take-over that is not finished is not forgotten. */
        (void)pthread_mutex_unlock(&k.mtx);
        return;
    }
    k.rec.phase = TK_ENDED;
    k.rec.owners = 0;
    for (int i = 0; i < TMR_SLOTS; i++) {
        k.rec.pid[i] = 0;
        k.rec.old_gen[i] = 0;
        k.rec.old_pid[i] = 0;
    }
    (void)put();
    (void)pthread_mutex_unlock(&k.mtx);
}

/* ---- the start ---- */

static void take_generations(void)
{
    for (int i = 0; i < TMR_SLOTS; i++) {
        if (k.rec.old_gen[i] > k.rec.gen[i]) {
            k.rec.gen[i] = k.rec.old_gen[i];
        }
        g.replica[i].gen = k.rec.gen[i]; /* the next one is one higher: no name is used twice */
    }
}

static void begin_safe_stop(void)
{
    k.latched_at_start = true;
    for (int i = 0; i < TMR_SLOTS; i++) {
        uint32_t top = k.rec.gen[i] > k.rec.old_gen[i] ? k.rec.gen[i] : k.rec.old_gen[i];

        g.replica[i].gen = top;
    }
}

/* Asks every holder, and decides. Returns true if the state is taken over; false: SAFE_STOP is latched. */
static bool read_and_decide(void)
{
    look_t *looks[2 * TMR_SLOTS] = { NULL };
    tk_survivor_t s[TK_SLOTS];
    char agree[16] = "";
    uint64_t until = deadline_now() + (2u * (uint64_t)g.deadline_ms + 500u) * 1000000u;
    uint64_t digest = 0;
    unsigned answered = 0;
    unsigned mask;

    memset(s, 0, sizeof s);
    for (int i = 0; i < k.nlisted; i++) {
        listed_t *p = &k.listed[i];

        if (p->holder) {
            looks[i] = look_start(p, true);
        } else if (exists(p->pid)) {
            tmr_log("takeover: slot=%d gen=%u pid=%d did not hold the state; it is stopped with the others", p->slot,
                    (unsigned)p->gen, (int)p->pid);
        }
    }
    for (int i = 0; i < k.nlisted; i++) {
        listed_t *p = &k.listed[i];
        look_t *l = looks[i];

        if (l == NULL) {
            continue;
        }
        look_wait(l, until);
        s[p->slot].found = p->verified;
        s[p->slot].answered = l->kind == NULL;
        s[p->slot].digest = l->digest;
        if (l->kind == NULL) {
            answered++;
            tmr_log("takeover: survivor slot=%d gen=%u pid=%d digest=%016llx", p->slot, (unsigned)p->gen, (int)p->pid,
                    (unsigned long long)l->digest);
        } else {
            tmr_warn("takeover: survivor slot=%d gen=%u pid=%d absent kind=%s", p->slot, (unsigned)p->gen, (int)p->pid,
                     l->kind);
        }
    }
    die_at("read");
    mask = tk_vote(s, &digest);
    if (mask == 0) {
        const char *reason = answered >= 2 ? "no_majority" : "too_few";

        tmr_warn("takeover: verdict=safe_stop reason=%s", reason);
        keep_latch(reason);
        return false;
    }
    for (int i = 0; i < k.nlisted; i++) {
        listed_t *p = &k.listed[i];

        if (looks[i] != NULL && (mask & (1u << p->slot)) != 0) {
            size_t n = strlen(agree);

            snprintf(agree + n, sizeof agree - n, "%s%d", n > 0 ? "," : "", p->slot);
            if (k.state == NULL) {
                k.state = looks[i]->state;
                k.len = (size_t)looks[i]->len;
            }
        }
    }
    k.digest = digest;
    tmr_log("takeover: verdict=take_over digest=%016llx agree=%s of survivors=%u", (unsigned long long)digest, agree,
            answered);
    die_at("verdict");
    return true;
}

/*
 * Reads the record through the descriptor keep_open() left. Called when this proxy holds the lock, and not
 * before: until then another proxy may be the group's and may still write to the record (review, finding 6).
 */
static void read_record(void)
{
    char a[TK_RECORD_COPY];
    char b[TK_RECORD_COPY];
    struct stat st;
    ssize_t na;
    ssize_t nb;
    int which;

    memset(a, 0, sizeof a);
    memset(b, 0, sizeof b);
    na = pread(k.fd, a, sizeof a, 0);
    nb = pread(k.fd, b, sizeof b, (off_t)TK_RECORD_COPY);
    if (na < 0 || nb < 0) {
        refuse("%s: the record cannot be read: %s", k.path, strerror(errno));
    }
    memset(&k.rec, 0, sizeof k.rec);
    which = tk_record_pick(a, b, &k.rec);
    if (which < 0 && (fstat(k.fd, &st) == -1 || st.st_size != 0)) {
        refuse("%s: the record holds no copy that is whole. Whether the group was in SAFE_STOP cannot be known from "
               "it; look at what is left of the group, then remove the file to form a new one%s", k.path, "");
    }
    if (which < 0) {
        memset(&k.rec, 0, sizeof k.rec);
        k.rec.phase = TK_NONE;
        snprintf(k.rec.service, sizeof k.rec.service, "%s", k.service);
    } else if (strcmp(k.rec.service, k.service) != 0) {
        /* The record of another group: nothing in it is about this one, and nothing is written to it. */
        (void)close(k.fd);
        fprintf(stderr, "tmr_proxy: fatal: -k %s: the record is that of the service %s, not of %s. Nothing was changed\n", k.path,
                k.rec.service, k.service);
        exit(1);
    }
    k.next_copy = which == 0 ? 1u : 0u;
}

/*
 * Called from main() when the proxy has its channel and before it has a thread or a status device: takes
 * the lock, then reads what the record says, and acts on it. Returns when the voter can run.
 */
void keep_begin(dispatch_t *dpp)
{
    char lock[TMR_NAME_MAX + 16];
    tk_start_t how;

    if (!k.on) {
        return;
    }
    if (!tmr_policy_typed()) {
        fputs("tmr_proxy: fatal: -k needs the security policy's type for the proxy (tmr_proxy_t), and this process has none\n",
              stderr);
        exit(1);
    }
    {
        /* Test hook: a wait between opening the record and taking the lock (S31 part 8). */
        const char *wait = k.test_hooks ? getenv("TMR_TEST_KEEP_WAIT_MS") : NULL;

        if (wait != NULL && wait[0] != '\0') {
            tmr_log("keep: test: waiting %s ms before the lock", wait);
            sleep_ms((unsigned)strtoul(wait, NULL, 10));
        }
    }
    snprintf(lock, sizeof lock, "tmr-proxy.%s", g.service);
    if (name_attach(dpp, lock, 0) == NULL) {
        int err = errno;

        if (err == EEXIST || err == EBUSY) {
            fprintf(stderr, "tmr_proxy: another tmr_proxy holds the name %s; nothing was changed\n", lock);
            exit(3);
        }
        fprintf(stderr, "tmr_proxy: fatal: -k: name_attach(%s): %s\n", lock, strerror(err));
        exit(1);
    }
    read_record(); /* with the lock held: what the record says now, not what it said when it was opened */
    tmr_log("keep: record=%s phase=%s starts=%u budget=%u owners=%u", k.path, tk_phase_name(k.rec.phase), k.rec.starts,
            g.restart_budget, k.rec.owners);
    for (int i = 0; i < TMR_SLOTS; i++) {
        bool owner = (k.rec.owners & (1u << i)) != 0;

        list(i, k.rec.gen[i], (pid_t)k.rec.pid[i], k.rec.phase == TK_SERVING && owner);
        list(i, k.rec.old_gen[i], (pid_t)k.rec.old_pid[i], k.rec.phase == TK_TAKEOVER && owner);
    }
    how = tk_start(k.rec.phase, k.rec.starts, g.restart_budget);
    switch (how) {
    case TK_START_SAFE_STOP:
        tmr_log("keep: start=safe_stop");
        begin_safe_stop();
        return;
    case TK_START_BUDGET:
        tmr_log("keep: start=restart_budget");
        keep_latch("restart_budget");
        begin_safe_stop();
        return;
    case TK_START_READ:
        (void)pthread_mutex_lock(&k.mtx);
        k.rec.starts++;
        written();
        tmr_log("keep: start=read");
        if (!read_and_decide()) {
            begin_safe_stop();
            return;
        }
        /* What an earlier take-over left unfinished goes before its place in the record is written over. */
        stop_listed(false, true);
        (void)pthread_mutex_lock(&k.mtx);
        if (k.rec.phase == TK_SERVING) {
            for (int i = 0; i < TMR_SLOTS; i++) {
                bool owner = (k.rec.owners & (1u << i)) != 0;

                k.rec.old_gen[i] = owner ? k.rec.gen[i] : 0;
                k.rec.old_pid[i] = owner ? k.rec.pid[i] : 0;
            }
        }
        k.rec.phase = TK_TAKEOVER;
        k.rec.digest = k.digest;
        take_generations();
        for (int i = 0; i < TMR_SLOTS; i++) {
            k.rec.pid[i] = 0;
        }
        written();
        k.pending = true;
        return;
    default:
        tmr_log("keep: start=form");
        stop_listed(true, true); /* nothing here holds a state that counts */
        (void)pthread_mutex_lock(&k.mtx);
        k.rec.phase = TK_FORMING;
        k.rec.reason[0] = '\0';
        k.rec.starts = 0;
        k.rec.owners = 0;
        k.rec.digest = 0;
        take_generations();
        for (int i = 0; i < TMR_SLOTS; i++) {
            k.rec.pid[i] = 0;
            k.rec.old_gen[i] = 0;
            k.rec.old_pid[i] = 0;
        }
        written();
        return;
    }
}

/* The proxy began in SAFE_STOP and no reset has ended that: it serves refusals and starts nothing. */
bool keep_latched(void)
{
    return k.on && k.latched_at_start;
}

/* ---- what the lifecycle tells the record ---- */

/* A generation is about to be ordered. Written before its process can exist. */
void keep_note_start(int slot, uint32_t gen)
{
    if (!k.on) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    k.rec.gen[slot] = gen;
    k.rec.pid[slot] = 0;
    written();
}

/* The pid of that generation's process is known, or (pid 0) the process is gone and collected. */
void keep_note_pid(int slot, uint32_t gen, pid_t pid)
{
    if (!k.on) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    if (k.rec.gen[slot] != gen || k.rec.pid[slot] == (int32_t)pid) {
        (void)pthread_mutex_unlock(&k.mtx);
        return;
    }
    k.rec.pid[slot] = (int32_t)pid;
    written();
}

/* The voting set has changed. Written before the next request is decided by it. */
void keep_owners(void)
{
    unsigned mask = 0;

    if (!k.on) {
        return;
    }
    for (int i = 0; i < TMR_SLOTS; i++) {
        mask |= lc_votes(g.replica[i].lc.state) ? 1u << i : 0u;
    }
    (void)pthread_mutex_lock(&k.mtx);
    if (k.rec.phase != TK_SERVING || k.rec.owners == mask) {
        (void)pthread_mutex_unlock(&k.mtx);
        return;
    }
    k.rec.owners = mask;
    written();
}

/* A request has been decided: the proxy works, and its starts are counted from nothing again. */
void keep_decided(void)
{
    if (!k.on) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    if (k.rec.starts == 0 || k.rec.phase != TK_SERVING) {
        (void)pthread_mutex_unlock(&k.mtx);
    } else {
        k.rec.starts = 0;
        written();
    }
    if (k.die != NULL && strcmp(k.die, "fatal") == 0) {
        tmr_fatal("test: a fatal error was asked for (TMR_TEST_TAKEOVER_DIE=fatal)");
    }
}

/* ---- the install ---- */

bool keep_installing(void)
{
    return k.on && k.pending;
}

static void ctl_send(replica_t *rp, unsigned op, const uint8_t *payload, size_t len)
{
    rp->ctl_outstanding = true;
    rp->ctl_id = ++g.ctl_seq;
    rp->ctl_op = op;
    rp->ctl_deadline_ns = deadline_now() + (uint64_t)g.resync_ms * 1000000u; /* resync_deadline() ends the wait */
    (void)pthread_mutex_lock(&rp->mtx);
    rp->ctl.pending = true;
    rp->ctl.id = rp->ctl_id;
    rp->ctl.op = op;
    rp->ctl.payload = payload;
    rp->ctl.payload_len = len;
    (void)pthread_cond_signal(&rp->cv);
    (void)pthread_mutex_unlock(&rp->mtx);
}

/* A new replica of a take-over has connected and answered PING: it is given the state. */
void keep_connected(int slot)
{
    unsigned up = 0;

    k.step[slot] = KS_SET;
    for (int i = 0; i < TMR_SLOTS; i++) {
        up += k.step[i] != KS_NONE ? 1u : 0u;
    }
    if (up == TMR_SLOTS) {
        die_at("started");
    }
    ctl_send(&g.replica[slot], TMR_CTL_SET_STATE, k.state, k.len);
}

/* The start of a replica has failed: whatever it was being given is over. */
void keep_replica_lost(int slot)
{
    k.step[slot] = KS_NONE;
}

/* A worker has finished with a control message. Returns false if it is not one of the take-over's. */
bool keep_on_ctl_done(long value)
{
    int slot = tmr_pack_slot(value);
    replica_t *rp;
    char why[80] = "";
    long rc;
    int err;
    bool dead;

    if (!k.on || !k.pending || slot < 0 || slot >= TMR_SLOTS || !g.replica[slot].ctl_outstanding
        || tmr_pack_seq(value) != (g.replica[slot].ctl_id & 0xFFFFFFFFFFull)
        || (k.step[slot] != KS_SET && k.step[slot] != KS_VERIFY)) {
        return false;
    }
    rp = &g.replica[slot];
    rp->ctl_outstanding = false;
    rp->ctl_deadline_ns = 0;
    (void)pthread_mutex_lock(&rp->mtx);
    rc = rp->ctl.rc;
    err = rp->ctl.err;
    dead = rp->ctl.dead;
    (void)pthread_mutex_unlock(&rp->mtx);

    if (k.step[slot] == KS_SET) {
        if (dead) {
            snprintf(why, sizeof why, "set_state_send_error(%s)", strerror(err));
        } else if (rc == -1) {
            snprintf(why, sizeof why, "set_state_error(%s)", strerror(err));
        } else if (rc != 0) {
            snprintf(why, sizeof why, "set_state_error(status %ld)", rc);
        } else {
            k.step[slot] = KS_VERIFY;
            ctl_send(rp, TMR_CTL_GET_STATE, NULL, 0);
            return true;
        }
    } else if (dead) {
        snprintf(why, sizeof why, "get_state_send_error(%s)", strerror(err));
    } else if (rc < 0 || (size_t)rc != k.len || memcmp(rp->ctl_reply, k.state, k.len) != 0) {
        snprintf(why, sizeof why, "verify_mismatch");
    } else {
        k.step[slot] = KS_DONE;
        tmr_log("takeover: installed slot=%d gen=%u pid=%d bytes=%zu digest=%016llx", slot, (unsigned)rp->gen,
                (int)rp->pid, k.len, (unsigned long long)tmr_digest64(rp->ctl_reply, k.len));
        lifecycle_promote(slot);
        return true;
    }
    k.step[slot] = KS_NONE;
    lifecycle_fail_start(slot, why);
    return true;
}

/* ---- the gate ---- */

/*
 * All three replicas are in the voting set and the service name is about to be attached. A group that
 * was formed is written down as serving. A take-over is committed here: the record first, then the old
 * replicas are stopped. Blocks while they go.
 */
void keep_gate(void)
{
    if (!k.on) {
        return;
    }
    if (k.pending) {
        die_at("installed");
    }
    (void)pthread_mutex_lock(&k.mtx);
    k.rec.phase = TK_SERVING;
    k.rec.reason[0] = '\0';
    k.rec.owners = (1u << TMR_SLOTS) - 1u;
    k.rec.digest = 0;
    written();
    if (!k.pending) {
        return;
    }
    tmr_log("takeover: committed phase=SERVING generations %u %u %u", (unsigned)g.replica[0].gen, (unsigned)g.replica[1].gen,
            (unsigned)g.replica[2].gen);
    die_at("committed");
    stop_listed(true, true);
    die_at("stopped");
    (void)pthread_mutex_lock(&k.mtx);
    for (int i = 0; i < TMR_SLOTS; i++) {
        k.rec.old_gen[i] = 0;
        k.rec.old_pid[i] = 0;
    }
    written();
    k.pending = false;
    k.takeovers++;
    tmr_log("takeover completed: mode=TRIPLEX bytes=%zu digest=%016llx starts=%u", k.len, (unsigned long long)k.digest,
            k.rec.starts);
}

/* ---- the operator's reset of a latched group ---- */

/* Before the group is formed anew: what the record still names is stopped. Blocks while it goes. */
void keep_before_reform(void)
{
    if (!k.on || !k.latched_at_start) {
        return;
    }
    stop_listed(true, true);
    (void)pthread_mutex_lock(&k.mtx);
    for (int i = 0; i < TMR_SLOTS; i++) {
        k.rec.pid[i] = 0;
        k.rec.old_gen[i] = 0;
        k.rec.old_pid[i] = 0;
    }
    k.rec.owners = 0;
    written();
}

/* The reset has given the group three new replicas: the latch is ended. */
void keep_reformed(void)
{
    if (!k.on) {
        return;
    }
    (void)pthread_mutex_lock(&k.mtx);
    k.rec.phase = TK_SERVING;
    k.rec.reason[0] = '\0';
    k.rec.starts = 0;
    k.rec.owners = (1u << TMR_SLOTS) - 1u;
    written();
    k.latched_at_start = false;
    tmr_log("keep: reset: the latch is ended phase=SERVING");
}

/* The option's lines of the status file. Called by the status thread. */
size_t keep_status(char *buf, size_t size)
{
    tk_record_t r;
    int n;

    if (!k.on) {
        return 0;
    }
    (void)pthread_mutex_lock(&k.mtx);
    r = k.rec;
    (void)pthread_mutex_unlock(&k.mtx);
    n = snprintf(buf, size, "keep_record=%s\nkeep_phase=%s\nkeep_starts=%u\nkeep_owners=%u\nkeep_reason=%s\ntakeovers=%llu\n",
                 k.path, tk_phase_name(r.phase), r.starts, r.owners, r.reason[0] != '\0' ? r.reason : "-",
                 (unsigned long long)k.takeovers);
    return n < 0 ? 0 : (size_t)n < size ? (size_t)n : size - 1u;
}
