/*
 * tmr_proxy deadlines. PLAN.md section 2.5.
 *
 * All deadlines belong to the voter: the request deadline of every open
 * request and the start deadline of every replica that is being started.
 * The proxy sets one POSIX timer on CLOCK_MONOTONIC, with a pulse to the
 * proxy's channel as its event, for the earliest of them. Our code gives that
 * pulse the supervisor priority, above the clients'.
 *
 * The timer is the only mechanism: the workers' sends carry no timeout. The
 * voter kills a replica that misses its deadline, and expects its worker's
 * send to end with that.
 *
 * The timer is never disarmed. When nothing is pending it is left to expire
 * once more; the voter finds nothing overdue and that is all.
 */
#include "proxy.h"

#include <errno.h>
#include <signal.h>
#include <string.h>
#include <time.h>

static timer_t timer;
static uint64_t armed_ns; /* the expiry the timer is set to; 0 if it has fired or was never set */

uint64_t deadline_now(void)
{
    struct timespec ts;

    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

void deadline_init(void)
{
    struct sigevent ev;

    /* Not registered with MsgRegisterEvent(): the timer and the channel are both the proxy's own. */
    SIGEV_PULSE_INIT(&ev, g.self_coid, (short)g.supervisor_prio, TMR_PULSE_DEADLINE, 0);
    if (timer_create(CLOCK_MONOTONIC, &ev, &timer) == -1) {
        tmr_fatal("timer_create: %s", strerror(errno));
    }
}

void deadline_arm(uint64_t when_ns)
{
    struct itimerspec its;

    if (when_ns == 0 || when_ns == armed_ns) {
        return;
    }
    memset(&its, 0, sizeof its);
    its.it_value.tv_sec = (time_t)(when_ns / 1000000000u);
    its.it_value.tv_nsec = (long)(when_ns % 1000000000u);
    if (timer_settime(timer, (int)TIMER_ABSTIME, &its, NULL) == -1) {
        tmr_fatal("timer_settime: %s", strerror(errno));
    }
    armed_ns = when_ns;
}

void deadline_fired(void)
{
    armed_ns = 0;
}
