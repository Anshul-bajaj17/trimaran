/*
 * Replica lifecycle. See fsm.h for the transition table and PLAN.md section
 * 2.6 for what the states mean.
 */
#include "fsm.h"

void lc_init(lc_t *lc, unsigned budget)
{
    lc->state = LC_DOWN;
    lc->budget = budget;
    lc->attempts = 0;
}

bool lc_votes(lc_state_t s)
{
    return s == LC_HEALTHY || s == LC_SUSPECT;
}

static lc_step_t go(lc_t *lc, lc_state_t to, unsigned actions)
{
    lc_step_t r = { .valid = true, .from = lc->state, .to = to, .actions = actions };

    lc->state = to;
    return r;
}

lc_step_t lc_step(lc_t *lc, lc_event_t ev)
{
    lc_step_t refused = { .valid = false, .from = lc->state, .to = lc->state, .actions = 0 };

    switch (lc->state) {
    case LC_DOWN:
        if (ev == LC_EV_START) {
            if (lc->attempts >= lc->budget) {
                return go(lc, LC_FAILED, LC_ACT_GAVE_UP);
            }
            lc->attempts++;
            return go(lc, LC_RESTARTING, LC_ACT_SPAWN);
        }
        break;
    case LC_RESTARTING:
        if (ev == LC_EV_CONNECTED) {
            return go(lc, LC_RESYNCING, 0);
        }
        if (ev == LC_EV_FAULT) {
            return go(lc, LC_FAULTY, LC_ACT_KILL);
        }
        break;
    case LC_RESYNCING:
        if (ev == LC_EV_RESYNC_OK) {
            return go(lc, LC_HEALTHY, LC_ACT_JOINED);
        }
        if (ev == LC_EV_FAULT) {
            return go(lc, LC_FAULTY, LC_ACT_KILL);
        }
        break;
    case LC_HEALTHY:
        if (ev == LC_EV_PROVED) {
            lc->attempts = 0;
            return go(lc, LC_HEALTHY, 0);
        }
        if (ev == LC_EV_SUSPECT) {
            return go(lc, LC_SUSPECT, 0);
        }
        if (ev == LC_EV_FAULT) {
            return go(lc, LC_FAULTY, LC_ACT_KILL | LC_ACT_LEFT);
        }
        break;
    case LC_SUSPECT:
        if (ev == LC_EV_CLEARED) {
            return go(lc, LC_HEALTHY, 0);
        }
        if (ev == LC_EV_FAULT) {
            return go(lc, LC_FAULTY, LC_ACT_KILL | LC_ACT_LEFT);
        }
        break;
    case LC_FAULTY:
        if (ev == LC_EV_GONE) {
            return go(lc, LC_DOWN, 0);
        }
        break;
    case LC_FAILED:
        if (ev == LC_EV_RESET) {
            lc->attempts = 0;
            return go(lc, LC_DOWN, 0);
        }
        break;
    default:
        break;
    }
    return refused;
}

const char *lc_state_name(lc_state_t s)
{
    switch (s) {
    case LC_DOWN:
        return "DOWN";
    case LC_RESTARTING:
        return "RESTARTING";
    case LC_RESYNCING:
        return "RESYNCING";
    case LC_HEALTHY:
        return "HEALTHY";
    case LC_SUSPECT:
        return "SUSPECT";
    case LC_FAULTY:
        return "FAULTY";
    case LC_FAILED:
        return "FAILED";
    default:
        return "?";
    }
}

const char *lc_event_name(lc_event_t ev)
{
    switch (ev) {
    case LC_EV_START:
        return "START";
    case LC_EV_CONNECTED:
        return "CONNECTED";
    case LC_EV_RESYNC_OK:
        return "RESYNC_OK";
    case LC_EV_SUSPECT:
        return "SUSPECT";
    case LC_EV_CLEARED:
        return "CLEARED";
    case LC_EV_FAULT:
        return "FAULT";
    case LC_EV_GONE:
        return "GONE";
    case LC_EV_RESET:
        return "RESET";
    case LC_EV_PROVED:
        return "PROVED";
    default:
        return "?";
    }
}
