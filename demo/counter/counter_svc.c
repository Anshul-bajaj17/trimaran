/*
 * counter_svc [-B] [-C | -H] [-p <bytes> | -Z] [-f <fault>]... <name>
 *
 * Toy service: a 64-bit total, with ADD and GET; MIX, which answers from its
 * argument alone; and NAP, which answers after a given time. It is an
 * ordinary QNX server, a name_attach() name and a MsgReceive() loop, and
 * knows nothing about replication. It does two things for the proxy's sake:
 * it takes its name as its last argument, so three replicas can run, and it
 * gives and takes its state through libtmr_replica (one call in the loop and
 * the two functions get_state and set_state), so a restarted replica can be
 * brought up to date. With the library comes its rule about who is
 * answered: a replica answers the process that started it, its proxy, and
 * refuses every other sender with EPERM.
 *
 * Two other builds of this program exist for one test, the update of one
 * replica at a time (S24 part 7, PLAN.md 14.1): a group whose slots do not
 * all run the same program. They are this file compiled with
 * -DCOUNTER_VARIANT=<n> (the Makefile's counter_svc_v_answer and
 * counter_svc_v_state):
 *   1  answers every ADD with one bit of the total flipped. Its state is the
 *      same, so it takes the state of the two others and is then outvoted
 *      at its first ADD.
 *   2  its state is eight bytes longer. It refuses the state of the two
 *      others, so it never votes.
 * Each says which build it is when it has its name.
 *
 * -B  bare: the service is run on its own, without a proxy, and answers the
 *     counter's requests from every sender. The tests use it for a single
 *     unprotected service. The proxy's control messages are still taken
 *     from the process that started it only (include/tmr/replica.h).
 * -C  behave as a service that knows nothing of the state contract: the
 *     proxy's control messages are not recognised and are answered like any
 *     other unknown message, with EINVAL.
 * -H  as -C, and a message of a type the service does not know is not
 *     answered at all. Some servers are written like that.
 * -p  the state is the total followed by <bytes> more bytes that are worked
 *     out from the total. For tests with a state of some size, and with one
 *     that is larger than the proxy accepts.
 * -Z  the state this replica gives and takes is empty: 0 bytes. That is right
 *     for a service that keeps nothing from one request to the next, so the
 *     tests use it with MIX requests only. For the smallest state there is.
 *
 * -f plants a fault for the tests. <fault> is <match>:<kind>:<n>[:<ms>]
 *   <match>  the fault applies only if this text occurs in the service's own
 *            name; ".r1." picks the replica in slot 1, ".r1.g2" its second
 *            generation (and its twentieth), an empty <match> every replica
 *   <kind>   faults inside a request; <n> says which: the n-th ADD or MIX
 *            request this replica handles
 *              pause    after applying the request, wait <ms> milliseconds
 *                       before replying; with no <ms>, or 0, wait for ever
 *              spin     as "pause" for ever, but burning CPU
 *              corrupt  reply to that one request with a wrong value; what
 *                       the service holds stays right
 *            not a fault, a slow replica; <n> is not used
 *              lag      wait <ms> milliseconds before applying every ADD
 *                       request: this replica is the last to have applied a
 *                       request, and has not applied it yet when the two
 *                       others have answered (S33)
 *              tardy    wait <ms> milliseconds after applying every ADD
 *                       request, before answering it: for that long the
 *                       request is applied and has no answer (S33)
 *            faults at the start, before the name is registered; they strike
 *            a replica whose generation is greater than <n>, the generation
 *            being the number after ".g" at the end of its name, so 0 means
 *            every replica and 1 every replica but the first
 *              exit     exit with status 3
 *              stall    never register the name: wait for ever
 *              late     register the name <ms> milliseconds late
 *              nocontract  behave as with -C: a later replica of a service that
 *                       has the state contract, which has lost it
 *            a fault after the start; <n> is not used
 *              quit     exit <ms> milliseconds after answering the first
 *                       PING of the proxy
 *            faults inside the proxy's GET_STATE and SET_STATE; <n> says
 *            which: the n-th one this replica answers, or every one if 0
 *              slowget  take <ms> milliseconds over GET_STATE
 *              badget   give a state with one bit wrong; the state held
 *                       stays right
 *              longget  give the state and one byte more: the right bytes,
 *                       and a wrong length
 *              thinget  answer with the length of the state and send no
 *                       byte of it
 *              exitget  exit inside GET_STATE
 *              hangget  never answer GET_STATE
 *              slowset  take <ms> milliseconds over SET_STATE
 *              failset  refuse SET_STATE with EIO
 *              exitset  exit inside SET_STATE
 *              hangset  never answer SET_STATE
 *              badset   accept SET_STATE but keep a state with one bit wrong
 *              longset  accept SET_STATE and keep the state with one byte
 *                       added at its end: what this replica gives back from
 *                       then on is right as far as it was given, and longer
 * A replica that does any of these first prints a line, so a test can tell
 * what it did.
 *
 * One more fault needs no option: on SIGUSR2 a replica flips one bit of the
 * total it holds and prints a line. Nothing else changes, so the replica goes
 * on answering, from a state that is now wrong. This is the silent state
 * corruption of test S5. Which bit depends on the slot in the replica's name
 * (bit 3 for slot 0, 4 for slot 1, 5 for slot 2), so that two replicas hit
 * by it do not end up wrong in the same way: the same corruption in two
 * replicas at once is outside what any vote of three can find.
 *
 * And one thing for the tests to look at: on SIGUSR1 a replica prints the total
 * it holds, "counter_svc: <name> holds total=<n>". A test reads a replica's
 * total that way, because a replica does not answer a test's GET: it
 * answers only its proxy.
 */
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/iomsg.h>
#include <sys/neutrino.h>

#include "counter.h"
#include "tmr/privilege.h"
#include "tmr/protocol.h"
#include "tmr/replica.h"

#ifndef COUNTER_VARIANT
#define COUNTER_VARIANT 0
#endif
/* Bytes this build's state has beyond the total and the padding (variant 2). */
#define VARIANT_STATE_BYTES ((size_t)(COUNTER_VARIANT == 2 ? 8 : 0))

#define FAULTS_MAX 16
#define PAD_MAX    (1024u * 1024u)
#define NAP_MAX_MS 10000u
#define FLIP_BIT   3u /* SIGUSR2 flips this bit of the total, counted up by the replica's slot */

enum fault_kind {
    FAULT_LAG, FAULT_TARDY,
    FAULT_PAUSE, FAULT_SPIN, FAULT_CORRUPT,                                      /* in a request */
    FAULT_EXIT, FAULT_STALL, FAULT_LATE, FAULT_NOCONTRACT,                       /* at the start */
    FAULT_QUIT,                                                                  /* after the first PING */
    FAULT_SLOWGET, FAULT_BADGET, FAULT_EXITGET, FAULT_HANGGET,                   /* in GET_STATE */
    FAULT_LONGGET, FAULT_THINGET,
    FAULT_SLOWSET, FAULT_FAILSET, FAULT_EXITSET, FAULT_HANGSET, FAULT_BADSET,    /* in SET_STATE */
    FAULT_LONGSET
};

static const struct {
    const char     *word;
    enum fault_kind kind;
} kinds[] = {
    { "lag", FAULT_LAG },         { "tardy", FAULT_TARDY },
    { "pause", FAULT_PAUSE },     { "spin", FAULT_SPIN },       { "corrupt", FAULT_CORRUPT },
    { "exit", FAULT_EXIT },       { "stall", FAULT_STALL },     { "late", FAULT_LATE },
    { "nocontract", FAULT_NOCONTRACT },
    { "quit", FAULT_QUIT },
    { "slowget", FAULT_SLOWGET }, { "badget", FAULT_BADGET },   { "exitget", FAULT_EXITGET },
    { "hangget", FAULT_HANGGET },
    { "longget", FAULT_LONGGET }, { "thinget", FAULT_THINGET },
    { "slowset", FAULT_SLOWSET }, { "failset", FAULT_FAILSET }, { "exitset", FAULT_EXITSET },
    { "hangset", FAULT_HANGSET }, { "badset", FAULT_BADSET },   { "longset", FAULT_LONGSET },
};

struct fault {
    char            match[32];
    enum fault_kind kind;
    unsigned long   at; /* <n>; what it counts depends on the kind */
    unsigned long   ms;
};

static struct fault faults[FAULTS_MAX];
static int n_faults;

/* What this replica is and holds. */
static struct {
    const char   *name;
    uint64_t      total;
    size_t        pad;     /* -p: bytes of state after the total */
    int           empty;   /* -Z: the state given and taken is 0 bytes */
    size_t        extra;   /* fault "longset": bytes this replica has added to the state it was given */
    unsigned long handled; /* ADD and MIX requests so far; the faults in a request count them */
    unsigned long gets;    /* GET_STATE calls so far */
    unsigned long sets;    /* SET_STATE calls so far */
} svc;

static volatile sig_atomic_t flip_pending;
static volatile sig_atomic_t show_pending;
static int wake_coid = -1; /* a connection to this replica's own channel, once there is one */
static int no_contract; /* -C, -H or the fault "nocontract": the proxy's control messages are not recognised */

/*
 * SIGUSR1 and SIGUSR2. The loop acts on the flag between two messages. The
 * handler also sends a pulse to the replica's own channel, so that the loop
 * does not wait in MsgReceive() with a flag set; it receives again on EINTR.
 */
static void on_signal(int signo)
{
    int saved = errno;

    if (signo == SIGUSR2) {
        flip_pending = 1;
    } else {
        show_pending = 1;
    }
    if (wake_coid != -1) {
        (void)MsgSendPulse(wake_coid, -1, _PULSE_CODE_MINAVAIL, 0);
    }
    errno = saved;
}

static void usage(void)
{
    fprintf(stderr, "usage: counter_svc [-B] [-C | -H] [-p <state padding bytes> | -Z] [-f <match>:<kind>:<n>[:<ms>]]... <name>\n"
                    "  kinds: pause spin corrupt | exit stall late nocontract | quit |\n"
                    "         slowget badget exitget hangget longget thinget |\n"
                    "         slowset failset exitset hangset badset longset\n");
}

static int parse_fault(const char *spec)
{
    struct fault *f = &faults[n_faults];
    const char *kind = strchr(spec, ':');
    const char *at;
    const char *ms;
    size_t len;
    size_t k;

    if (n_faults == FAULTS_MAX || kind == NULL) {
        return -1;
    }
    len = (size_t)(kind - spec);
    if (len >= sizeof f->match) {
        return -1;
    }
    memcpy(f->match, spec, len);
    f->match[len] = '\0';
    kind++;
    at = strchr(kind, ':');
    if (at == NULL) {
        return -1;
    }
    len = (size_t)(at - kind);
    for (k = 0; k < sizeof kinds / sizeof kinds[0]; k++) {
        if (strlen(kinds[k].word) == len && strncmp(kind, kinds[k].word, len) == 0) {
            break;
        }
    }
    if (k == sizeof kinds / sizeof kinds[0]) {
        return -1;
    }
    f->kind = kinds[k].kind;
    f->at = strtoul(at + 1, NULL, 10);
    ms = strchr(at + 1, ':');
    f->ms = ms != NULL ? strtoul(ms + 1, NULL, 10) : 0;
    n_faults++;
    return 0;
}

static void sleep_ms(unsigned long ms)
{
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000u), .tv_nsec = (long)(ms % 1000u) * 1000000L };
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

static void wait_for_ever(void) __attribute__((noreturn));

static void wait_for_ever(void)
{
    for (;;) {
        (void)pause();
    }
}

/*
 * The fault of this kind planted for this replica and for count n, or NULL.
 * With every_if_zero, a fault planted with <n> = 0 strikes whatever n is.
 */
static const struct fault *planted(enum fault_kind kind, unsigned long n, int every_if_zero)
{
    for (int i = 0; i < n_faults; i++) {
        const struct fault *f = &faults[i];

        if (f->kind == kind && strstr(svc.name, f->match) != NULL && (f->at == n || (every_if_zero && f->at == 0))) {
            return f;
        }
    }
    return NULL;
}

/* The fault of this kind planted for this replica, whatever its <n>, or NULL. */
static const struct fault *planted_any(enum fault_kind kind)
{
    for (int i = 0; i < n_faults; i++) {
        if (faults[i].kind == kind && strstr(svc.name, faults[i].match) != NULL) {
            return &faults[i];
        }
    }
    return NULL;
}

/* The slot in a replica name "<service>.r<slot>.g<generation>"; 0 if the name is not of that form. */
static unsigned slot_of(const char *name)
{
    const char *r = strstr(name, ".r");

    return r != NULL && r[2] >= '0' && r[2] <= '2' && r[3] == '.' ? (unsigned)(r[2] - '0') : 0;
}

/* The generation in a replica name "<service>.r<slot>.g<generation>"; 0 if the name does not end like that. */
static unsigned long generation_of(const char *name)
{
    const char *g = strrchr(name, 'g');

    if (g == NULL || g == name || g[-1] != '.' || g[1] == '\0') {
        return 0;
    }
    return strtoul(g + 1, NULL, 10);
}

/* Applies the faults planted for the start of this replica. Returns unless the replica is to exit or stall. */
static void strike_at_start(void)
{
    unsigned long gen = generation_of(svc.name);

    for (int i = 0; i < n_faults; i++) {
        const struct fault *f = &faults[i];

        if (strstr(svc.name, f->match) == NULL || gen <= f->at) {
            continue;
        }
        switch (f->kind) {
        case FAULT_EXIT:
            printf("counter_svc: %s exiting at start\n", svc.name);
            exit(3);
        case FAULT_STALL:
            printf("counter_svc: %s stalling at start\n", svc.name);
            wait_for_ever();
        case FAULT_LATE:
            printf("counter_svc: %s registering its name %lu ms late\n", svc.name, f->ms);
            sleep_ms(f->ms);
            break;
        case FAULT_NOCONTRACT:
            printf("counter_svc: %s running without the state contract\n", svc.name);
            no_contract = 1;
            break;
        default:
            break;
        }
    }
}

/* Applies the faults planted for request number n. Returns true if the reply is to be corrupted. */
static int strike(unsigned long n)
{
    static volatile unsigned long burn;
    const struct fault *f = planted(FAULT_PAUSE, n, 0);

    if (f != NULL) {
        if (f->ms == 0) {
            printf("counter_svc: %s pausing in request %lu\n", svc.name, n);
            wait_for_ever();
        }
        sleep_ms(f->ms);
    }
    if (planted(FAULT_SPIN, n, 0) != NULL) {
        printf("counter_svc: %s spinning in request %lu\n", svc.name, n);
        for (;;) {
            burn++;
        }
    }
    return planted(FAULT_CORRUPT, n, 0) != NULL;
}

static void *quit_thread(void *arg)
{
    unsigned long ms = *(const unsigned long *)arg;

    sleep_ms(ms);
    printf("counter_svc: %s exiting %lu ms after its first PING\n", svc.name, ms);
    (void)fflush(stdout);
    _exit(4);
}

/*
 * The state, for libtmr_replica: the total, then the padding, which is
 * worked out from the total so that equal totals give equal bytes.
 */
static size_t get_state(void *ctx, void *buf, size_t cap)
{
    size_t need = svc.empty ? 0 : sizeof svc.total + svc.pad + svc.extra + VARIANT_STATE_BYTES;
    const struct fault *f;
    uint8_t *p = buf;

    (void)ctx;
    svc.gets++;
    if ((f = planted(FAULT_SLOWGET, svc.gets, 1)) != NULL) {
        printf("counter_svc: %s taking %lu ms over GET_STATE\n", svc.name, f->ms);
        sleep_ms(f->ms);
    }
    if (planted(FAULT_EXITGET, svc.gets, 1) != NULL) {
        printf("counter_svc: %s exiting inside GET_STATE\n", svc.name);
        exit(5);
    }
    if (planted(FAULT_HANGGET, svc.gets, 1) != NULL) {
        printf("counter_svc: %s hanging inside GET_STATE\n", svc.name);
        wait_for_ever();
    }
    if (need > cap || need == 0) {
        return need;
    }
    memcpy(p, &svc.total, sizeof svc.total);
    for (size_t i = 0; i < svc.pad; i++) {
        p[sizeof svc.total + i] = (uint8_t)(svc.total + i);
    }
    for (size_t i = 0; i < svc.extra; i++) {
        p[sizeof svc.total + svc.pad + i] = 0xEEu;
    }
    memset(p + sizeof svc.total + svc.pad + svc.extra, 0x56, VARIANT_STATE_BYTES);
    if (planted(FAULT_BADGET, svc.gets, 1) != NULL) {
        printf("counter_svc: %s giving a wrong state in GET_STATE\n", svc.name);
        p[0] ^= 1u;
    }
    if (planted(FAULT_LONGGET, svc.gets, 1) != NULL && need < cap) {
        printf("counter_svc: %s giving its state and one byte more in GET_STATE\n", svc.name);
        p[need] = 0xEEu;
        return need + 1;
    }
    return need;
}

static int set_state(void *ctx, const void *buf, size_t len)
{
    const struct fault *f;

    (void)ctx;
    svc.sets++;
    if (len != (svc.empty ? 0 : sizeof svc.total + svc.pad + VARIANT_STATE_BYTES)) {
        return EINVAL;
    }
    if ((f = planted(FAULT_SLOWSET, svc.sets, 1)) != NULL) {
        printf("counter_svc: %s taking %lu ms over SET_STATE\n", svc.name, f->ms);
        sleep_ms(f->ms);
    }
    if (planted(FAULT_EXITSET, svc.sets, 1) != NULL) {
        printf("counter_svc: %s exiting inside SET_STATE\n", svc.name);
        exit(6);
    }
    if (planted(FAULT_HANGSET, svc.sets, 1) != NULL) {
        printf("counter_svc: %s hanging inside SET_STATE\n", svc.name);
        wait_for_ever();
    }
    if (planted(FAULT_FAILSET, svc.sets, 1) != NULL) {
        printf("counter_svc: %s refusing SET_STATE\n", svc.name);
        return EIO;
    }
    if (svc.empty) {
        return 0;
    }
    memcpy(&svc.total, buf, sizeof svc.total);
    if (planted(FAULT_BADSET, svc.sets, 1) != NULL) {
        printf("counter_svc: %s keeping a wrong state after SET_STATE\n", svc.name);
        svc.total ^= 1u;
    }
    if (planted(FAULT_LONGSET, svc.sets, 1) != NULL) {
        printf("counter_svc: %s keeping the state with one byte added after SET_STATE\n", svc.name);
        svc.extra = 1;
    }
    return 0;
}

static tmr_replica_ops_t state_ops = { get_state, set_state, NULL, 0 };

static uint64_t current_priority(void)
{
    struct sched_param sp;
    int policy;

    (void)pthread_getschedparam(pthread_self(), &policy, &sp);
    return (uint64_t)sp.sched_curpriority;
}

int main(int argc, char **argv)
{
    union {
        struct _pulse      pulse;
        counter_req_t      req;
        struct tmr_ctl_hdr ctl;
        uint16_t           type;
    } rx;
    static unsigned long quit_ms;
    struct _msg_info info;
    struct sigaction sa;
    name_attach_t *att;
    int silent = 0;
    int pinged = 0;
    int opt;

    /* Not root, and no ability but the one our code keeps for its name (include/tmr/privilege.h). Before anything else is done. */

    if (tmr_service_not_root("counter_svc") != 0) {

        return 1;

    }

    while ((opt = getopt(argc, argv, "BCHp:Zf:")) != -1) {
        switch (opt) {
        case 'B':
            state_ops.any_sender = 1;
            break;
        case 'C':
            no_contract = 1;
            break;
        case 'H':
            no_contract = 1;
            silent = 1;
            break;
        case 'p':
            svc.pad = (size_t)strtoul(optarg, NULL, 10);
            if (svc.pad > PAD_MAX) {
                usage();
                return 2;
            }
            break;
        case 'Z':
            svc.empty = 1;
            break;
        case 'f':
            if (parse_fault(optarg) != 0) {
                usage();
                return 2;
            }
            break;
        default:
            usage();
            return 2;
        }
    }
    if (argc - optind != 1) {
        usage();
        return 2;
    }
    svc.name = argv[optind];
    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    strike_at_start();

    /* No SA_RESTART: the loop takes EINTR from MsgReceive() as the cue to act on the flags. */
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGUSR1, &sa, NULL);
    (void)sigaction(SIGUSR2, &sa, NULL);

    att = name_attach(NULL, svc.name, 0);
    if (att == NULL) {
        fprintf(stderr, "counter_svc: name_attach(%s): %s\n", svc.name, strerror(errno));
        return 1;
    }
    wake_coid = ConnectAttach(0, 0, att->chid, _NTO_SIDE_CHANNEL, 0);
    if (COUNTER_VARIANT == 1) {
        printf("counter_svc: %s is the build that answers ADD differently\n", svc.name);
    } else if (COUNTER_VARIANT == 2) {
        printf("counter_svc: %s is the build whose state is %zu bytes longer\n", svc.name, VARIANT_STATE_BYTES);
    }

    for (;;) {
        counter_rep_t rep;
        rcvid_t rcvid;

        if (flip_pending) {
            flip_pending = 0;
            svc.total ^= UINT64_C(1) << (FLIP_BIT + slot_of(svc.name));
            printf("counter_svc: %s flipped a bit of its total\n", svc.name);
        }
        if (show_pending) {
            show_pending = 0;
            printf("counter_svc: %s holds total=%" PRIu64 "\n", svc.name, svc.total);
        }
        rcvid = MsgReceive(att->chid, &rx, sizeof rx, &info);
        if (rcvid == -1) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "counter_svc: MsgReceive: %s\n", strerror(errno));
            return 1;
        }
        if (rcvid == 0) {
            /* _PULSE_CODE_DISCONNECT: the service detaches the connection (ConnectDetach()). */
            if (rx.pulse.code == _PULSE_CODE_DISCONNECT) {
                (void)ConnectDetach(rx.pulse.scoid);
            }
            continue;
        }

        /* The one call the state contract asks for. The proxy's control messages end here. */
        if (!no_contract) {
            int ctl = info.msglen >= (int64_t)sizeof rx.ctl && rx.ctl.type == TMR_CTL_TYPE
                      && rx.ctl.magic == TMR_CTL_MAGIC;
            int ping = ctl && rx.ctl.op == TMR_CTL_PING;

            if (ctl && rx.ctl.op == TMR_CTL_GET_STATE && planted(FAULT_THINGET, svc.gets + 1, 1) != NULL) {
                /* Answered here and not by the library, which always sends what it announces. */
                svc.gets++;
                printf("counter_svc: %s giving the length of its state and no byte of it in GET_STATE\n", svc.name);
                (void)MsgReply(rcvid, (long)(sizeof svc.total + svc.pad + svc.extra), NULL, 0);
                continue;
            }
            if (tmr_replica_filter(&state_ops, rcvid, &rx, (size_t)info.msglen)) {
                const struct fault *f = planted_any(FAULT_QUIT);

                if (ping && !pinged && f != NULL) {
                    pthread_t t;

                    quit_ms = f->ms;
                    (void)pthread_create(&t, NULL, quit_thread, &quit_ms);
                }
                pinged = pinged || ping;
                continue;
            }
        }

        if (info.msglen >= (int64_t)sizeof rx.type && rx.type <= _IO_MAX) {
            (void)MsgError(rcvid, ENOSYS); /* a type up to _IO_MAX: answered ENOSYS; this is not a resource manager */
            continue;
        }
        if (silent && info.msglen >= (int64_t)sizeof rx.type && rx.type != COUNTER_MSG_TYPE) {
            printf("counter_svc: %s not answering a message of type 0x%x\n", svc.name, (unsigned)rx.type);
            continue; /* no reply is sent */
        }
        if (info.msglen < (int64_t)sizeof rx.req || rx.req.type != COUNTER_MSG_TYPE || rx.req.zero != 0) {
            (void)MsgError(rcvid, EINVAL);
            continue;
        }
        switch (rx.req.op) {
        case COUNTER_OP_ADD: {
            const struct fault *lag = planted_any(FAULT_LAG);

            if (lag != NULL && lag->ms != 0) {
                sleep_ms(lag->ms);
            }
            svc.total += rx.req.delta;
            rep.total = svc.total;
            if (strike(++svc.handled)) {
                rep.total ^= 1u;
            }
            lag = planted_any(FAULT_TARDY);
            if (lag != NULL && lag->ms != 0) {
                sleep_ms(lag->ms);
            }
            if (COUNTER_VARIANT == 1) {
                rep.total ^= 2u;
            }
            break;
        }
        case COUNTER_OP_GET:
            rep.total = svc.total;
            break;
        case COUNTER_OP_PRIO:
            rep.total = current_priority();
            break;
        case COUNTER_OP_MIX:
            rep.total = counter_mix(rx.req.delta);
            if (strike(++svc.handled)) {
                rep.total ^= 1u;
            }
            break;
        case COUNTER_OP_NAP:
            if (rx.req.delta > NAP_MAX_MS) {
                (void)MsgError(rcvid, EINVAL);
                continue;
            }
            sleep_ms((unsigned long)rx.req.delta);
            rep.total = svc.total;
            break;
        default:
            (void)MsgError(rcvid, EINVAL);
            continue;
        }
        (void)MsgReply(rcvid, EOK, &rep, sizeof rep);
    }
}
