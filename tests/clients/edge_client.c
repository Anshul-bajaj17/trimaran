/*
 * edge_client <name> timeout <delta>
 * edge_client <name> signal  <delta>
 * edge_client <name> die     <delta>
 * edge_client <name> pulse
 * edge_client <name> io
 * edge_client <name> big
 *
 * Test client for S9 (PLAN.md 7.2 and the table in 2.3): a client that is
 * interrupted while its request is in flight. The test script makes the
 * service slow for these requests, so that the interruption comes while the
 * client is still waiting for its answer. The last two cases are for S13: messages the
 * proxy answers itself, without sending them to a replica.
 *
 *   timeout  ADD with a 20 ms TimerTimeout() set on the send
 *   signal   ADD during which SIGUSR1 arrives after 20 ms
 *   die      a child opens the service, sends ADD and is killed with SIGKILL
 *            20 ms later; the parent then reads the total
 *   pulse    sends the service a pulse carrying the code the proxy's own
 *            workers use, then reads the total
 *   io       sends a message that begins like a QNX I/O message (_IO_READ),
 *            which the proxy answers with ENOSYS, then reads the total
 *   big      sends a GET padded to 8192 bytes, more than the proxy accepts,
 *            which it answers with EMSGSIZE, then reads the total
 *
 * It prints what happened as "edge_client: <case>: key=value ..." and leaves
 * the judgement to the script. Exit status 0 unless it could not run.
 */
#include <errno.h>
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
#include <sys/wait.h>

#include "counter.h"

#define INTERRUPT_AFTER_MS 20u

static volatile sig_atomic_t handler_ran;

static void on_usr1(int signo)
{
    (void)signo;
    handler_ran = 1;
}

static void sleep_ms(unsigned ms)
{
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000u), .tv_nsec = (long)(ms % 1000u) * 1000000L };
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

static const char *result_text(long status, int err)
{
    return status == -1 ? strerror(err) : "no error";
}

static long get_total(int coid, uint64_t *total)
{
    counter_req_t req = { .type = COUNTER_MSG_TYPE, .op = COUNTER_OP_GET };
    counter_rep_t rep = { .total = UINT64_MAX };
    long status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);

    *total = rep.total;
    return status;
}

/* "edge_client serve <name>": a stand-in service without libtmr_replica that answers every message with status 0 and no bytes. */
static int serve(const char *name)
{
    name_attach_t *at = name_attach(NULL, name, 0);

    if (at == NULL) {
        return 1;
    }
    for (;;) {
        char buf[512];
        long rcvid = (long)MsgReceive(at->chid, buf, sizeof buf, NULL);

        if (rcvid > 0) {
            (void)MsgReply((rcvid_t)rcvid, 0, NULL, 0);
        } else if (rcvid == -1 && errno != EINTR) {
            return 1;
        }
    }
}

/* edge_client <name>, with no other argument: a replica for the "tail" case. It has no state contract and no library. A request's delta says how many bytes it replies with, each 0x5A. */
static int serve_tail(const char *name)
{
    name_attach_t *att = name_attach(NULL, name, 0);

    if (att == NULL) {
        fprintf(stderr, "edge_client: name_attach(%s): %s\n", name, strerror(errno));
        return 1;
    }
    for (;;) {
        counter_req_t msg;
        uint8_t out[256];
        size_t n;
        int rcvid;

        memset(&msg, 0, sizeof msg);
        rcvid = (int)MsgReceive(att->chid, &msg, sizeof msg, NULL);
        if (rcvid == -1) {
            if (errno == EINTR) {
                continue;
            }
            return 1;
        }
        if (rcvid == 0) {
            continue;
        }
        if (msg.type != COUNTER_MSG_TYPE) {
            (void)MsgError(rcvid, EINVAL);
            continue;
        }
        n = (size_t)msg.delta;
        if (n > sizeof out) {
            n = sizeof out;
        }
        memset(out, 0x5A, sizeof out);
        (void)MsgReply(rcvid, 0, out, n);
    }
}

int main(int argc, char **argv)
{
    counter_req_t req = { .type = COUNTER_MSG_TYPE, .op = COUNTER_OP_ADD };
    counter_rep_t rep = { .total = UINT64_MAX };
    const char *what;
    uint64_t total = 0;
    long status;
    int coid = -1;
    int err;

    if (argc == 3 && strcmp(argv[1], "serve") == 0) {
        return serve(argv[2]);
    }
    if (argc == 2) {
        return serve_tail(argv[1]);
    }
    if (argc < 3) {
        fprintf(stderr, "usage: edge_client <name> timeout|signal|die <delta>\n       edge_client <name> pulse|io|big\n");
        return 2;
    }
    what = argv[2];
    req.delta = argc > 3 ? strtoull(argv[3], NULL, 10) : 0;
    (void)setvbuf(stdout, NULL, _IOLBF, 0);

    for (int tries = 0; tries < 500 && coid == -1; tries++) {
        coid = name_open(argv[1], 0);
        if (coid == -1) {
            sleep_ms(10);
        }
    }
    if (coid == -1) {
        printf("edge_client: name_open(%s): %s\n", argv[1], strerror(errno));
        return 1;
    }

    if (strcmp(what, "timeout") == 0) {
        uint64_t ns = (uint64_t)INTERRUPT_AFTER_MS * 1000000u;

        (void)TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY, NULL, &ns, NULL);
        status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);
        err = errno;
        printf("edge_client: timeout: status=%ld result=\"%s\" total=%llu\n", status, result_text(status, err),
               (unsigned long long)rep.total);
    } else if (strcmp(what, "signal") == 0) {
        struct sigaction sa;
        struct sigevent ev;
        struct itimerspec its = { .it_value = { .tv_sec = 0, .tv_nsec = (long)INTERRUPT_AFTER_MS * 1000000L } };
        timer_t timer;

        memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_usr1; /* no SA_RESTART */
        (void)sigemptyset(&sa.sa_mask);
        (void)sigaction(SIGUSR1, &sa, NULL);
        SIGEV_SIGNAL_INIT(&ev, SIGUSR1);
        if (timer_create(CLOCK_MONOTONIC, &ev, &timer) == -1 || timer_settime(timer, 0, &its, NULL) == -1) {
            printf("edge_client: signal: cannot arm the timer: %s\n", strerror(errno));
            return 1;
        }
        status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);
        err = errno;
        printf("edge_client: signal: status=%ld result=\"%s\" handler_ran=%d total=%llu\n", status,
               result_text(status, err), (int)handler_ran, (unsigned long long)rep.total);
    } else if (strcmp(what, "die") == 0) {
        int wstatus = 0;
        int child_note = 0;
        int pfd[2];
        pid_t child;

        if (pipe(pfd) == -1) {
            printf("edge_client: die: pipe: %s\n", strerror(errno));
            return 1;
        }
        fflush(stdout);
        child = fork();
        if (child == 0) {
            int own;
            int e = 0;

            own = name_open(argv[1], 0);
            (void)!write(pfd[1], &e, sizeof e); /* tells the parent the send is next */
            (void)MsgSend(own, &req, sizeof req, &rep, sizeof rep);
            _exit(0);
        }
        (void)close(pfd[1]);
        if (read(pfd[0], &child_note, sizeof child_note) != (ssize_t)sizeof child_note) {
            printf("edge_client: die: the child did not start\n");
            return 1;
        }
        sleep_ms(INTERRUPT_AFTER_MS);
        (void)kill(child, SIGKILL);
        (void)waitpid(child, &wstatus, 0);
        status = get_total(coid, &total);
        err = errno;
        printf("edge_client: die: child_ended_by_signal=%d status=%ld result=\"%s\" total=%llu\n",
               WIFSIGNALED(wstatus) ? WTERMSIG(wstatus) : 0, status, result_text(status, err),
               (unsigned long long)total);
    } else if (strcmp(what, "pulse") == 0) {
        int rc = MsgSendPulse(coid, -1, _PULSE_CODE_MINAVAIL + 1, 12345);

        err = errno;
        status = get_total(coid, &total);
        printf("edge_client: pulse: sent=%s status=%ld result=\"%s\" total=%llu\n", rc == 0 ? "yes" : strerror(err),
               status, result_text(status, errno), (unsigned long long)total);
    } else if (strcmp(what, "io") == 0 || strcmp(what, "big") == 0) {
        static union {
            uint16_t      type;
            counter_req_t req;
            uint8_t       bytes[8192];
        } msg; /* zero-filled */
        size_t len;

        if (strcmp(what, "io") == 0) {
            msg.type = _IO_READ;
            len = sizeof msg.req;
        } else {
            msg.req.type = COUNTER_MSG_TYPE;
            msg.req.op = COUNTER_OP_GET;
            len = sizeof msg;
        }
        status = MsgSend(coid, &msg, len, &rep, sizeof rep);
        err = errno;
        printf("edge_client: %s: sent_bytes=%zu status=%ld result=\"%s\"", what, len, status, result_text(status, err));
        status = get_total(coid, &total);
        printf(" then status=%ld total=%llu\n", status, (unsigned long long)total);
    } else if (strcmp(what, "wide") == 0) {
        uint8_t buf[64];
        counter_req_t greq = { .type = COUNTER_MSG_TYPE, .op = COUNTER_OP_GET };
        unsigned tail_zero = 1;

        memset(buf, 0xFF, sizeof buf);
        status = MsgSend(coid, &greq, sizeof greq, buf, sizeof buf);
        err = errno;
        for (size_t i = sizeof(counter_rep_t); i < sizeof buf; i++) {
            if (buf[i] != 0) {
                tail_zero = 0;
            }
        }
        printf("edge_client: wide: status=%ld result=\"%s\" tail_zero=%u\n", status, result_text(status, err), tail_zero);
    } else if (strcmp(what, "tail") == 0) {
        unsigned bad_replies = 0;
        unsigned total_requests = 60;

        for (unsigned i = 0; i < total_requests; i++) {
            counter_req_t treq = { .type = COUNTER_MSG_TYPE, .op = COUNTER_OP_ADD };
            uint8_t rbuf[64];
            size_t want = (i % 3u == 0u) ? 64u : 4u;

            treq.delta = want;
            memset(rbuf, 0xEE, sizeof rbuf);
            status = MsgSend(coid, &treq, sizeof treq, rbuf, sizeof rbuf);
            err = errno;
            if (status != 0) {
                bad_replies++;
                printf("edge_client: tail: request %u: status=%ld result=\"%s\"\n", i, status, result_text(status, err));
                continue;
            }
            for (size_t j = 0; j < sizeof rbuf; j++) {
                unsigned expect = (j < want) ? 0x5Au : 0x00u;

                if ((unsigned)rbuf[j] != expect) {
                    bad_replies++;
                    printf("edge_client: tail: request %u (reply of %zu bytes): byte %zu is 0x%02x, expected 0x%02x\n", i,
                           want, j, (unsigned)rbuf[j], expect);
                    break;
                }
            }
        }
        printf("edge_client: tail: requests=%u bad=%u\n", total_requests, bad_replies);
    } else {
        fprintf(stderr, "edge_client: unknown case %s\n", what);
        return 2;
    }
    (void)name_close(coid);
    return 0;
}
