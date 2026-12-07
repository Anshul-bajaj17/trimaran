/* What a proxy that runs with -k decides when it starts. takeover.h says which rules these hold. */
#include "takeover.h"

tk_start_t tk_start(tk_phase_t phase, unsigned starts, unsigned budget)
{
    switch (phase) {
    case TK_SAFE_STOP:
        return TK_START_SAFE_STOP;
    case TK_SERVING:
    case TK_TAKEOVER:
        return starts >= budget ? TK_START_BUDGET : TK_START_READ;
    default:
        return TK_START_FORM; /* NONE, FORMING, ENDED: there is no state to take over */
    }
}

unsigned tk_vote(const tk_survivor_t s[TK_SLOTS], uint64_t *digest)
{
    for (int i = 0; i < TK_SLOTS; i++) {
        unsigned mask = 0;

        if (!s[i].found || !s[i].answered) {
            continue;
        }
        for (int j = 0; j < TK_SLOTS; j++) {
            if (s[j].found && s[j].answered && s[j].digest == s[i].digest) {
                mask |= 1u << j;
            }
        }
        if ((mask & (mask - 1u)) != 0) { /* two bits or more */
            *digest = s[i].digest;
            return mask;
        }
    }
    return 0;
}
