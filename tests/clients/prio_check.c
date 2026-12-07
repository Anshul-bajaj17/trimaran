/*
 * prio_check <name> <priority>...
 *
 * Test client for S8 (PLAN.md 7.2). For each priority given, it sets its own
 * priority to that value, asks the counter service which priority its thread
 * is running the request at (COUNTER_OP_PRIO), and compares.
 *
 * Through tmr_proxy the answer is voted like any other: it is delivered only
 * if two replicas report the same priority.
 * Prints one line per priority, then PASS or FAIL. Exit status 0 on PASS.
 */
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "counter.h"

int main(int argc, char **argv)
{
    int failed = 0;
    int coid = -1;

    if (argc < 3) {
        fprintf(stderr, "usage: prio_check <name> <priority>...\n");
        return 2;
    }
    for (int tries = 0; tries < 500 && coid == -1; tries++) {
        coid = name_open(argv[1], 0);
        if (coid == -1) {
            struct timespec ts = { 0, 10000000L };
            (void)nanosleep(&ts, NULL);
        }
    }
    if (coid == -1) {
        printf("prio_check: name_open(%s): %s\nFAIL\n", argv[1], strerror(errno));
        return 1;
    }
    for (int i = 2; i < argc; i++) {
        counter_req_t req = { .type = COUNTER_MSG_TYPE, .op = COUNTER_OP_PRIO };
        counter_rep_t rep = { .total = UINT64_MAX };
        int prio = atoi(argv[i]);
        long status;

        if (pthread_setschedprio(pthread_self(), prio) != 0) {
            printf("prio_check: cannot run at priority %d\n", prio);
            failed = 1;
            continue;
        }
        status = MsgSend(coid, &req, sizeof req, &rep, sizeof rep);
        if (status != EOK) {
            printf("prio_check: client priority %d: request failed: %s\n", prio, strerror(errno));
            failed = 1;
        } else if (rep.total != (uint64_t)prio) {
            printf("prio_check: client priority %d: the service ran the request at %llu: NOT ok\n", prio,
                   (unsigned long long)rep.total);
            failed = 1;
        } else {
            printf("prio_check: client priority %d: the service ran the request at %llu: ok\n", prio,
                   (unsigned long long)rep.total);
        }
    }
    (void)name_close(coid);
    printf("%s\n", failed ? "FAIL" : "PASS");
    return failed;
}
