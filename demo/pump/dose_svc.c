/*
 * dose_svc [-B] [-S <seed>] [-L <ms>] [-F <fault>]... <name>
 *
 * The dose service of the infusion pump simulation (PLAN.md 6.8), as an
 * ordinary QNX server: a name_attach() name and a MsgReceive() loop. A
 * simulation: not a medical device, and not written to any standard.
 *
 * It holds the prescription and its own count of the volume delivered so
 * far, and answers each tick's request, which carries the flow the pump
 * measured during the last tick, with the rate to run (demo/pump/pump.h).
 * It gives and takes that state through libtmr_replica, so that a replica
 * that tmr_proxy restarts can be brought up to date. It is the same kind of
 * program as the lander's guidance_svc, and the proxy and the library are
 * the same for both.
 *
 * The same program runs protected, as the three replicas behind tmr_proxy
 * (dose.tmr), and alone, started with -B so that it answers its client:
 * under dose.single, started and restarted by the demos' restarter, and under dose.bare, where
 * nobody restarts it.
 *
 * -B  bare: answer the service's own requests from every sender. The
 *     proxy's control messages are still taken from the parent only.
 * -S  the seed the faults were drawn from; it is printed with each fault.
 * -L  a replica whose generation is 2 or more waits this long before it
 *     registers its name. For the demo: it makes a restart last long enough
 *     to be seen.
 * -F  a fault: <slot>:<kind>:<tick>[:<bit>]. <slot> is 0, 1 or 2, or * for
 *     every slot. A replica takes the faults of its own slot; a service
 *     whose name names no slot takes every fault. The fault strikes while
 *     the request of that tick is handled.
 *       flip     flip bit <bit> (0 to 191) of the state, then answer from it
 *       corrupt  answer this one request with bit <bit> (0 to 127) of the reply flipped
 *       crash    exit without answering
 *       hang     never answer, and never take another message
 *       exitget  exit inside the proxy's GET_STATE (<tick> is not used)
 *       hangget  never answer the proxy's GET_STATE (<tick> is not used)
 *     Before it acts the service prints one line:
 *       dose_svc: <name> fault seed=<s> tick=<t> kind=<kind> [bit=<b>]
 *     A service that is started again with the same options has a fresh state
 *     and takes the faults whose ticks are still to come.
 *
 * When it has registered its name the service prints the count it starts
 * with, which is always nothing delivered:
 *   dose_svc: <name> started pid=<pid> delivered_ul=0 prescribed_ul=<v>
 * so that the log of a service that is restarted shows each start, and that
 * the restarted service has lost the count of the one before.
 *
 * On SIGUSR1 the service prints the state it holds:
 *   dose_svc: <name> holds tick=<t> delivered_ul=<n> digest=<16 hex digits>
 */
#include <errno.h>
#include <inttypes.h>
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

#include "digest.h"
#include "pump.h"
#include "tmr/privilege.h"
#include "tmr/protocol.h"
#include "tmr/replica.h"

static struct {
    const char  *name;
    int          slot;  /* -1 if the name names none */
    unsigned     gen;   /* 0 if the name names none */
    uint64_t     seed;
    dose_state_t st;
    pfault_t     fault[PFAULTS_MAX];
    int          nfault;
} svc = { NULL, -1, 0, 0, { 0, 0, 0, 0, 0, 0 }, { { 0, 0, 0, 0 } }, 0 };

static volatile sig_atomic_t show_pending;

static void on_signal(int sig)
{
    (void)sig;
    show_pending = 1;
}

static void usage(void)
{
    fprintf(stderr, "usage: dose_svc [-B] [-S <seed>] [-L <ms>] [-F <slot|*>:<kind>:<tick>[:<bit>]]... <name>\n");
}

static void sleep_ms(unsigned long ms)
{
    struct timespec ts = { (time_t)(ms / 1000u), (long)(ms % 1000u) * 1000000L };

    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

static void hang(void)
{
    for (;;) {
        sleep_ms(1000000);
    }
}

/* "<slot|*>:<kind>:<tick>[:<bit>]" */
static int parse_fault(const char *spec)
{
    char kind[16];
    char slot[4];
    unsigned long tick = 0;
    int bit = 0;
    pfault_t *f;
    int n;

    if (svc.nfault >= PFAULTS_MAX) {
        return -1;
    }
    f = &svc.fault[svc.nfault];
    n = sscanf(spec, "%3[^:]:%15[^:]:%lu:%d", slot, kind, &tick, &bit);
    if (n < 3) {
        return -1;
    }
    f->slot = strcmp(slot, "*") == 0 ? -1 : atoi(slot);
    f->kind = pfault_kind_parse(kind);
    f->tick = (uint32_t)tick;
    f->arg = bit;
    if (f->kind == PFAULT_NONE || f->slot < -1 || f->slot > 2 || bit < 0
        || (f->kind == PFAULT_FLIP && bit >= DOSE_STATE_BITS) || (f->kind == PFAULT_CORRUPT && bit > 127)) {
        return -1;
    }
    svc.nfault++;
    return 0;
}

/* The fault of this kind that is for this service and strikes at this tick (any tick if tick is 0), or NULL. */
static const pfault_t *planted(int kind, uint32_t tick)
{
    for (int i = 0; i < svc.nfault; i++) {
        const pfault_t *f = &svc.fault[i];

        if (f->kind == kind && (tick == 0 || f->tick == tick) && (svc.slot < 0 || f->slot < 0 || f->slot == svc.slot)) {
            return f;
        }
    }
    return NULL;
}

static void announce(const pfault_t *f, uint32_t tick)
{
    if (f->kind == PFAULT_FLIP || f->kind == PFAULT_CORRUPT) {
        printf("dose_svc: %s fault seed=%" PRIu64 " tick=%u kind=%s bit=%d\n", svc.name, svc.seed, (unsigned)tick,
               pfault_kind_name(f->kind), f->arg);
    } else {
        printf("dose_svc: %s fault seed=%" PRIu64 " tick=%u kind=%s\n", svc.name, svc.seed, (unsigned)tick,
               pfault_kind_name(f->kind));
    }
    (void)fflush(stdout);
}

static void flip(void *p, int bit)
{
    uint8_t *b = p;

    b[bit / 8] ^= (uint8_t)(1u << (bit % 8));
}

static size_t get_state(void *ctx, void *buf, size_t cap)
{
    const pfault_t *f;

    (void)ctx;
    if ((f = planted(PFAULT_EXITGET, 0)) != NULL) {
        announce(f, svc.st.tick);
        exit(3);
    }
    if ((f = planted(PFAULT_HANGGET, 0)) != NULL) {
        announce(f, svc.st.tick);
        hang();
    }
    if (cap >= sizeof svc.st) {
        memcpy(buf, &svc.st, sizeof svc.st);
    }
    return sizeof svc.st;
}

static int set_state(void *ctx, const void *buf, size_t len)
{
    (void)ctx;
    if (len != sizeof svc.st) {
        return EINVAL;
    }
    memcpy(&svc.st, buf, sizeof svc.st);
    return 0;
}

static tmr_replica_ops_t state_ops = { get_state, set_state, NULL, 0 };

/* The slot and generation in a name of the form <service>.r<slot>.g<gen>; -1 and 0 if it has none. */
static void parse_name(const char *name)
{
    const char *r = strstr(name, ".r");
    const char *g = strrchr(name, 'g');

    if (r != NULL && r[2] >= '0' && r[2] <= '2' && r[3] == '.') {
        svc.slot = r[2] - '0';
    }
    if (g != NULL && g > name && g[-1] == '.' && g[1] >= '0' && g[1] <= '9') {
        svc.gen = (unsigned)strtoul(g + 1, NULL, 10);
    }
}

int main(int argc, char **argv)
{
    union {
        struct _pulse      pulse;
        dose_req_t         req;
        struct tmr_ctl_hdr ctl;
        uint16_t           type;
    } rx;
    unsigned long late_ms = 0;
    struct _msg_info info;
    struct sigaction sa;
    name_attach_t *att;
    int opt;

    /* Not root, and no ability but the one our code keeps for its name (include/tmr/privilege.h). Before anything else is done. */

    if (tmr_service_not_root("dose_svc") != 0) {

        return 1;

    }

    while ((opt = getopt(argc, argv, "BS:L:F:")) != -1) {
        switch (opt) {
        case 'B':
            state_ops.any_sender = 1;
            break;
        case 'S':
            svc.seed = strtoull(optarg, NULL, 0);
            break;
        case 'L':
            late_ms = strtoul(optarg, NULL, 10);
            break;
        case 'F':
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
    dose_init(&svc.st);
    parse_name(svc.name);
    (void)setvbuf(stdout, NULL, _IOLBF, 0);

    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGUSR1, &sa, NULL);

    if (late_ms > 0 && svc.gen >= 2) {
        sleep_ms(late_ms);
    }
    att = name_attach(NULL, svc.name, 0);
    if (att == NULL) {
        fprintf(stderr, "dose_svc: name_attach(%s): %s\n", svc.name, strerror(errno));
        return 1;
    }
    printf("dose_svc: %s started pid=%d delivered_ul=%d prescribed_ul=%d\n", svc.name, (int)getpid(),
           (int)svc.st.delivered_ul, (int)svc.st.rx_volume_ul);

    for (;;) {
        const pfault_t *f;
        dose_rep_t rep;
        rcvid_t rcvid;

        if (show_pending) {
            show_pending = 0;
            printf("dose_svc: %s holds tick=%u delivered_ul=%d digest=%016" PRIx64 "\n", svc.name,
                   (unsigned)svc.st.tick, (int)svc.st.delivered_ul, tmr_digest64(&svc.st, sizeof svc.st));
        }
        rcvid = MsgReceive(att->chid, &rx, sizeof rx, &info);
        if (rcvid == -1) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "dose_svc: MsgReceive: %s\n", strerror(errno));
            return 1;
        }
        if (rcvid == 0) {
            if (rx.pulse.code == _PULSE_CODE_DISCONNECT) {
                (void)ConnectDetach(rx.pulse.scoid);
            }
            continue;
        }
        /* The one call the state contract asks for: the proxy's control messages end here, and so does
         * every message that does not come from the proxy, unless the service runs bare. */
        if (tmr_replica_filter(&state_ops, rcvid, &rx, (size_t)info.msglen)) {
            continue;
        }
        if (info.msglen >= (int64_t)sizeof rx.type && rx.type <= _IO_MAX) {
            (void)MsgError(rcvid, ENOSYS);
            continue;
        }
        if (info.msglen < (int64_t)sizeof rx.req || rx.req.type != DOSE_MSG_TYPE || rx.req.op != DOSE_OP_STEP || rx.req.zero != 0) {
            (void)MsgError(rcvid, EINVAL);
            continue;
        }
        if ((f = planted(PFAULT_CRASH, rx.req.tick)) != NULL) {
            announce(f, rx.req.tick);
            exit(3);
        }
        if ((f = planted(PFAULT_HANG, rx.req.tick)) != NULL) {
            announce(f, rx.req.tick);
            hang();
        }
        if ((f = planted(PFAULT_FLIP, rx.req.tick)) != NULL) {
            announce(f, rx.req.tick);
            flip(&svc.st, f->arg);
        }
        dose_step(&svc.st, &rx.req, &rep);
        if ((f = planted(PFAULT_CORRUPT, rx.req.tick)) != NULL) {
            announce(f, rx.req.tick);
            flip(&rep, f->arg);
        }
        (void)MsgReply(rcvid, EOK, &rep, sizeof rep);
    }
}
