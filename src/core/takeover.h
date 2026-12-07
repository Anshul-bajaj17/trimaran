/*
 * What a proxy that runs with -k decides when it starts (PLAN.md 13.13.2, steps N0 and N3), as two pure
 * functions, tested on the build host against an oracle written separately (tests/host/test_takeover.c).
 *
 * The rules they hold:
 *   - a group that never served (no record, FORMING) or was ended on purpose (ENDED) is formed anew,
 *     and no replica that is left of it is ever asked for a state;
 *   - a latched SAFE_STOP stays SAFE_STOP, whatever is still running;
 *   - a group that was serving is never formed anew by the proxy itself: its state is taken over when
 *     two survivors give the same digest, and in every other case the group is in SAFE_STOP;
 *   - a proxy that has been started as often as the restart budget allows without one request being
 *     decided in between latches SAFE_STOP and reads nothing.
 */
#ifndef TMR_TAKEOVER_H
#define TMR_TAKEOVER_H

#include <stdbool.h>
#include <stdint.h>

#include "record.h"

typedef enum {
    TK_START_FORM,       /* form a new group */
    TK_START_SAFE_STOP,  /* the record's latch stands: serve refusals, start nothing */
    TK_START_BUDGET,     /* latch SAFE_STOP with the reason restart_budget */
    TK_START_READ        /* look for the survivors and ask them for their state */
} tk_start_t;

/* starts: the count the record held when this proxy started, before this start was added to it. */
tk_start_t tk_start(tk_phase_t phase, unsigned starts, unsigned budget);

typedef struct {
    bool     found;    /* the replica the record names for the slot is there: its name led to its pid */
    bool     answered; /* it gave a digest in time */
    uint64_t digest;
} tk_survivor_t;

/*
 * The vote on the survivors' digests. Returns the slots, as bits, whose digest is the one that two or
 * three of them gave, and puts that digest into *digest; or 0 if no two survivors agree.
 */
unsigned tk_vote(const tk_survivor_t s[TK_SLOTS], uint64_t *digest);

#endif
