/*
 * counter_client [-w <microseconds>] [-p <priority>] [-s | -x | -u <shift>:<bits> [-K]] <name> <n>
 * counter_client -g <name>
 * counter_client -N <milliseconds> <name>
 * counter_client -a <delta> <name>
 *
 * Test client. Sends n ADD requests with known deltas to the counter service
 * registered as <name> and checks every reply. It cannot tell whether <name>
 * is one counter_svc or a tmr_proxy in front of three.
 *
 * <n> may be 0: the client then goes on until it receives SIGTERM, finishes
 * the request it is in and reports. SIGTERM ends a counted run early in the
 * same way.
 *
 * What a reply must carry depends on who else uses the counter:
 *   (default)  nobody else. Every reply must carry exactly the running total
 *              the client expects.
 *   -s         other clients share the counter, so the exact total is not
 *              predictable. Every reply must have grown by at least this
 *              client's delta since its previous reply, and a test script
 *              adds up the "acked_sum" of all clients and compares that with
 *              the service's total.
 *   -u <shift>:<bits>
 *              other clients share the counter, and each keeps to a field of
 *              its own in the 64-bit total: this client's is the <bits> bits
 *              from bit <shift> up. It always adds 1 << <shift>, so its
 *              field counts its own requests and nobody else's, and every
 *              reply must show the field at exactly the number of this
 *              client's requests that were answered so far. A request that
 *              was lost, or applied twice, shows in the very next reply,
 *              whatever the other clients are doing. The client stops before
 *              its field would overflow into the next one.
 *   -x         send MIX requests instead of ADD. MIX is answered from its
 *              argument alone, so with -x the service is used as a stateless
 *              one; every reply must be counter_mix() of the delta sent.
 *
 * Output: a "progress <i>" line every 100 requests, then
 *   counter_client: acked_sum=<s> first_total=<t0> last_total=<t> interleaved=<k>
 *   counter_client: requests=<n> correct=<c> wrong=<w> errors=<e>
 * and PASS or FAIL.
 *   requests   requests sent
 *   correct    the reply carried an acceptable total
 *   wrong      a reply arrived with anything else in it
 *   errors     MsgSend() failed; the request got no answer
 *   acked_sum  the deltas of all requests that were answered
 *   interleaved  replies whose total had grown by more than this client's
 *              delta, which shows another client's request came in between
 * Before the ADDs it sends one request with an unknown op and expects the
 * service's EINVAL back; that exercises the error path end to end.
 * Exit status: 0 only if every request sent was correct.
 *
 * -K  keep going when the service's proxy is restarted (PLAN.md 13.13.5; needs -u). The client takes a
 *     send that fails with ESRCH or EBADF for the server gone: "no answer", not "not done"; it closes the
 *     connection, opens the name again, waiting while it does not exist, and goes on. For the one request
 *     that got no answer it accepts either outcome in its next reply, its field one higher or two, and
 *     says which it was; anything else is a wrong answer. Any other error (EIO from a group in SAFE_STOP)
 *     is counted and the client goes on. It prints
 *       counter_client: reconnects=<n> in_doubt=<n> in_doubt_applied=<n>
 *     and passes if no answer was wrong, whatever the errors.
 * -H <file>  with -u: while <file> exists the client sends nothing. Before it waits it prints, once,
 *       counter_client: held field=<f> in_doubt=<0|1> sent=<n>
 *     where <f> is its field as the answers so far have told it, and in_doubt is 1 if its last request
 *     got no answer (-K) and no answer after it has yet shown whether it was applied. A script that holds
 *     every client can then compare the service's state with what the clients were told (S33).
 * -w  pause between requests, so a test script has time to interfere
 *     half-way. No timing is measured.
 * -p  run at this priority.
 * -g  only read the total and print "total=<t>".
 * -N  only send one NAP request, which the service answers after that many
 *     milliseconds, and print "nap=<ms> total=<t>". A test uses it to have a
 *     request in flight for a while.
 * -a  only send one ADD request, with nothing before it, and print
 *     "add=<delta> total=<t>". A test uses it to send a request straight to
 *     a replica, which must refuse it.
 */
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "counter.h"

#define OPEN_WAIT_MS 5000u
#define SHOWN_MAX    5u /* problems printed in full; the rest are only counted */

enum mode { MODE_ALONE, MODE_SHARED, MODE_FIELD, MODE_STATELESS };

static volatile sig_atomic_t stop;

static void on_term(int signo)
{
    (void)signo;
    stop = 1;
}

static void usage(void)
{
    fprintf(stderr,
            "usage: counter_client [-w <microseconds>] [-p <priority>] [-s | -x | -u <shift>:<bits>] <name> <n>\n"
            "       counter_client -g <name>\n"
            "       counter_client -N <milliseconds> <name>\n"
            "       counter_client -a <delta> <name>\n"
            "  <n> = 0: go on until SIGTERM\n");
}

static void sleep_us(unsigned long us)
{
    struct timespec ts = { .tv_sec = (time_t)(us / 1000000u), .tv_nsec = (long)(us % 1000000u) * 1000L };
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
    }
}

/* The delta of request i (1-based). Any fixed, non-constant sequence will do. */
static uint64_t delta_for(unsigned long i)
{
    return (uint64_t)(i % 97u) + 1u;
}

static int open_service(const char *name)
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

int main(int argc, char **argv)
{
    struct sigaction sa;
    counter_req_t req;
    counter_rep_t rep;
    enum mode mode = MODE_ALONE;
    unsigned long wait_us = 0;
    unsigned long n = 0;
    unsigned long nap_ms = 0;
    unsigned long add_delta = 0;
    unsigned long sent = 0;
    unsigned long correct = 0;
    unsigned long wrong = 0;
    unsigned long errors = 0;
    unsigned long interleaved = 0;
    unsigned shown = 0;
    unsigned shift = 0;
    unsigned bits = 0;
    uint64_t mask = 0;
    uint64_t field = 0; /* MODE_FIELD: what this client's field must show after the next answered request, less one */
    uint64_t field_start;
    uint64_t expected;
    uint64_t first_total;
    uint64_t acked_sum = 0;
    const char *name;
    long status;
    int priority = 0;
    int modes = 0;
    int get_only = 0;
    int nap_only = 0;
    int add_only = 0;
    int keep = 0;             /* -K */
    const char *hold_file = NULL; /* -H */
    int in_doubt_now = 0;     /* the request before this one got no answer because its server was gone */
    unsigned long reconnects = 0;
    unsigned long in_doubt = 0;
    unsigned long in_doubt_applied = 0;
    int error_path_ok;
    int coid;
    int opt;

    while ((opt = getopt(argc, argv, "w:p:sxu:gN:a:KH:")) != -1) {
        switch (opt) {
        case 'w':
            wait_us = strtoul(optarg, NULL, 10);
            break;
        case 'H':
            hold_file = optarg;
            break;
        case 'p':
            priority = atoi(optarg);
            break;
        case 's':
            mode = MODE_SHARED;
            modes++;
            break;
        case 'x':
            mode = MODE_STATELESS;
            modes++;
            break;
        case 'u':
            if (sscanf(optarg, "%u:%u", &shift, &bits) != 2 || bits == 0 || bits > 32 || shift + bits > 63) {
                usage();
                return 2;
            }
            mode = MODE_FIELD;
            modes++;
            break;
        case 'g':
            get_only = 1;
            break;
        case 'K':
            keep = 1;
            break;
        case 'N':
            nap_only = 1;
            nap_ms = strtoul(optarg, NULL, 10);
            break;
        case 'a':
            add_only = 1;
            add_delta = strtoul(optarg, NULL, 10);
            break;
        default:
            usage();
            return 2;
        }
    }
    if (argc - optind != (get_only || nap_only || add_only ? 1 : 2) || modes > 1
        || get_only + nap_only + add_only > 1 || (keep && mode != MODE_FIELD)) {
        usage();
        return 2;
    }
    name = argv[optind];
    if (!get_only && !nap_only && !add_only) {
        n = strtoul(argv[optind + 1], NULL, 10);
    }
    setvbuf(stdout, NULL, _IOLBF, 0);

    /* SIGTERM: finish the request in hand, then report. No SA_RESTART: the loop takes EINTR from a send as the end. */
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_term;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGTERM, &sa, NULL);

    if (priority > 0 && pthread_setschedprio(pthread_self(), priority) != 0) {
        printf("counter_client: cannot run at priority %d\nFAIL\n", priority);
        return 1;
    }
    coid = open_service(name);
    if (coid == -1) {
        printf("counter_client: name_open(%s): %s\nFAIL\n", name, strerror(errno));
        return 1;
    }

    memset(&req, 0, sizeof req);
    req.type = COUNTER_MSG_TYPE;
    if (nap_only) {
        req.op = COUNTER_OP_NAP;
        req.delta = nap_ms;
        memset(&rep, 0xFF, sizeof rep);
        if (MsgSend(coid, &req, sizeof req, &rep, sizeof rep) != EOK) {
            printf("counter_client: nap=%lu failed: %s\nFAIL\n", nap_ms, strerror(errno));
            return 1;
        }
        printf("nap=%lu total=%llu\n", nap_ms, (unsigned long long)rep.total);
        return 0;
    }
    if (add_only) {
        req.op = COUNTER_OP_ADD;
        req.delta = add_delta;
        memset(&rep, 0xFF, sizeof rep);
        if (MsgSend(coid, &req, sizeof req, &rep, sizeof rep) != EOK) {
            printf("counter_client: add=%lu failed: %s\nFAIL\n", add_delta, strerror(errno));
            return 1;
        }
        printf("add=%lu total=%llu\n", add_delta, (unsigned long long)rep.total);
        return 0;
    }

    /* The starting total, so the client also works against a service that has been used before. */
    req.op = COUNTER_OP_GET;
    memset(&rep, 0xFF, sizeof rep);
    if (MsgSend(coid, &req, sizeof req, &rep, sizeof rep) != EOK) {
        printf("counter_client: cannot read the total: %s\nFAIL\n", strerror(errno));
        return 1;
    }
    if (get_only) {
        printf("total=%llu\n", (unsigned long long)rep.total);
        return 0;
    }
    expected = rep.total;
    first_total = rep.total;
    if (mode == MODE_FIELD) {
        mask = (UINT64_C(1) << bits) - 1u;
        field = (rep.total >> shift) & mask;
    }
    field_start = field;

    /* An unknown op must come back as the service's own error. */
    req.op = 0x7FFF;
    status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);
    error_path_ok = (status == -1 && errno == EINVAL);
    printf("counter_client: unknown op answered with %s: %s\n",
           status == -1 ? strerror(errno) : "a reply", error_path_ok ? "ok" : "NOT ok, expected EINVAL");

    for (unsigned long i = 1; (n == 0 || i <= n) && !stop; i++) {
        uint64_t delta = mode == MODE_FIELD ? UINT64_C(1) << shift : delta_for(i);
        int err;

        if (hold_file != NULL && mode == MODE_FIELD && access(hold_file, F_OK) == 0) {
            /* Between two requests: nothing of this client's is on its way. What it was told, for the script. */
            printf("counter_client: held field=%llu in_doubt=%d sent=%lu\n", (unsigned long long)field, in_doubt_now, sent);
            (void)fflush(stdout);
            while (!stop && access(hold_file, F_OK) == 0) {
                sleep_us(10000);
            }
            if (stop) {
                break;
            }
        }
        if (mode == MODE_FIELD && field == mask) {
            printf("counter_client: the field of %u bits is full after %llu requests; stopping\n", bits,
                   (unsigned long long)(field - field_start));
            break;
        }
        req.op = mode == MODE_STATELESS ? COUNTER_OP_MIX : COUNTER_OP_ADD;
        req.delta = delta;
        memset(&rep, 0xFF, sizeof rep);
        status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);
        err = errno;
        if (status == -1 && err == EINTR && stop) {
            /* EINTR after SIGTERM: the client counts this request as not applied and stops. */
            break;
        }
        sent++;
        if (status == -1) {
            errors++;
            if (shown++ < SHOWN_MAX) {
                printf("counter_client: request %lu failed: %s\n", i, strerror(err));
            }
            if (keep && (err == ESRCH || err == EBADF)) {
                /* ESRCH or EBADF: the client takes the server for gone. No answer is not "not done": the next reply will show which it was. */
                in_doubt++;
                in_doubt_now = 1;
                (void)name_close(coid);
                coid = -1;
                while (coid == -1 && !stop) {
                    coid = name_open(name, 0);
                    if (coid == -1) {
                        sleep_us(10000);
                    }
                }
                if (coid == -1) {
                    break;
                }
                reconnects++;
                printf("counter_client: request %lu got no answer; the name was opened again\n", i);
            }
        } else if (keep && in_doubt_now) {
            uint64_t got = (rep.total >> shift) & mask;

            in_doubt_now = 0;
            acked_sum += delta;
            if (status == EOK && (got == field + 1u || got == field + 2u)) {
                correct++;
                if (got == field + 2u) {
                    in_doubt_applied++;
                    acked_sum += delta;
                }
            } else {
                wrong++;
                if (shown++ < SHOWN_MAX) {
                    printf("counter_client: request %lu wrong after a reconnect: status %ld, field %u:%u shows %llu, expected %llu "
                           "or %llu (total %llu)\n",
                           i, status, shift, bits, (unsigned long long)got, (unsigned long long)(field + 1u),
                           (unsigned long long)(field + 2u), (unsigned long long)rep.total);
                }
            }
            field = status == EOK ? got : field + 1u;
            expected = rep.total;
        } else if (mode == MODE_STATELESS) {
            if (status == EOK && rep.total == counter_mix(delta)) {
                correct++;
            } else {
                wrong++;
                if (shown++ < SHOWN_MAX) {
                    printf("counter_client: request %lu wrong: status %ld answer %llu, expected %llu\n", i, status,
                           (unsigned long long)rep.total, (unsigned long long)counter_mix(delta));
                }
            }
        } else if (mode == MODE_FIELD) {
            uint64_t got = (rep.total >> shift) & mask;

            acked_sum += delta; /* the request was answered, so it counts as applied */
            if (status == EOK && got == field + 1u) {
                correct++;
            } else {
                wrong++;
                if (shown++ < SHOWN_MAX) {
                    printf("counter_client: request %lu wrong: status %ld, field %u:%u shows %llu, expected %llu "
                           "(total %llu)\n",
                           i, status, shift, bits, (unsigned long long)got, (unsigned long long)(field + 1u),
                           (unsigned long long)rep.total);
                }
            }
            /* Go on from what the service says, so that one lost or doubled request is counted once. */
            field = status == EOK ? got : field + 1u;
            expected = rep.total;
        } else if (status == EOK
                   && (mode == MODE_SHARED ? rep.total >= expected + delta : rep.total == expected + delta)) {
            correct++;
            acked_sum += delta;
            if (rep.total != expected + delta) {
                interleaved++;
            }
            expected = rep.total;
        } else {
            wrong++;
            acked_sum += delta; /* the request was answered, so count it as applied */
            if (shown++ < SHOWN_MAX) {
                printf("counter_client: request %lu wrong: status %ld total %llu, expected %s%llu\n", i, status,
                       (unsigned long long)rep.total, mode == MODE_SHARED ? "at least " : "",
                       (unsigned long long)(expected + delta));
            }
            expected = mode == MODE_SHARED ? rep.total : expected + delta;
        }
        if (i % 100 == 0) {
            printf("progress %lu\n", i);
        }
        if (wait_us != 0) {
            sleep_us(wait_us);
        }
    }

    if (coid != -1) {
        (void)name_close(coid);
    }
    if (keep) {
        printf("counter_client: reconnects=%lu in_doubt=%lu in_doubt_applied=%lu\n", reconnects, in_doubt, in_doubt_applied);
    }
    if (mode == MODE_FIELD) {
        printf("counter_client: field=%u:%u start=%llu end=%llu\n", shift, bits, (unsigned long long)field_start,
               (unsigned long long)field);
    }
    printf("counter_client: acked_sum=%llu first_total=%llu last_total=%llu interleaved=%lu\n",
           (unsigned long long)acked_sum, (unsigned long long)first_total, (unsigned long long)expected, interleaved);
    printf("counter_client: requests=%lu correct=%lu wrong=%lu errors=%lu\n", sent, correct, wrong, errors);
    if (keep ? sent > 0 && wrong == 0 && error_path_ok
             : sent > 0 && correct == sent && (n == 0 || stop || sent == n) && error_path_ok) {
        printf("PASS\n");
        return 0;
    }
    printf("FAIL\n");
    return 1;
}
