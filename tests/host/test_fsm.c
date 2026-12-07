/*
 * Host unit tests for the replica lifecycle (src/core/fsm.c). PLAN.md
 * sections 2.6 and 7.1.
 *
 * Part 1 holds its own copy of the transition table and checks every
 * (state, event) pair against it, with every budget and every count of
 * attempts: a pair is either in the table or it must be refused and change
 * nothing.
 *
 * Part 2 walks the restart budget the way a person would describe it.
 *
 * Part 3 runs every sequence of events up to a fixed length, and then long
 * seeded random sequences, beside a small model of what the proxy does with
 * the actions (is a process running, is the slot in the voting set, how many
 * starts since it last proved itself). The properties checked at every step are
 * listed above walk_step().
 */
#include "test.h"
#include "fsm.h"

#include <stdint.h>
#include <string.h>

/* The table, written out a second time. to == LC_STATE_COUNT marks a pair that cannot happen. */
struct row {
    lc_state_t to;
    unsigned   actions;
};

#define NO { LC_STATE_COUNT, 0 }

static const struct row table[LC_STATE_COUNT][LC_EVENT_COUNT] = {
    /*                 START                         CONNECTED            RESYNC_OK                     SUSPECT            CLEARED            FAULT                                     GONE          RESET           PROVED */
    [LC_DOWN]       = { { LC_RESTARTING, LC_ACT_SPAWN }, NO,              NO,                           NO,                NO,                NO,                                       NO,           NO,             NO },
    [LC_RESTARTING] = { NO,                         { LC_RESYNCING, 0 },  NO,                           NO,                NO,                { LC_FAULTY, LC_ACT_KILL },               NO,           NO,             NO },
    [LC_RESYNCING]  = { NO,                         NO,                   { LC_HEALTHY, LC_ACT_JOINED }, NO,                NO,                { LC_FAULTY, LC_ACT_KILL },               NO,           NO,             NO },
    [LC_HEALTHY]    = { NO,                         NO,                   NO,                           { LC_SUSPECT, 0 }, NO,                { LC_FAULTY, LC_ACT_KILL | LC_ACT_LEFT }, NO,           NO,             { LC_HEALTHY, 0 } },
    [LC_SUSPECT]    = { NO,                         NO,                   NO,                           NO,                { LC_HEALTHY, 0 }, { LC_FAULTY, LC_ACT_KILL | LC_ACT_LEFT }, NO,           NO,             NO },
    [LC_FAULTY]     = { NO,                         NO,                   NO,                           NO,                NO,                NO,                                       { LC_DOWN, 0 }, NO,           NO },
    [LC_FAILED]     = { NO,                         NO,                   NO,                           NO,                NO,                NO,                                       NO,           { LC_DOWN, 0 }, NO },
};

#define BUDGET_MAX 6u

static void test_table(void)
{
    unsigned listed = 0;

    for (unsigned budget = 1; budget <= BUDGET_MAX; budget++) {
        for (unsigned attempts = 0; attempts <= budget; attempts++) {
            for (int s = 0; s < LC_STATE_COUNT; s++) {
                for (int e = 0; e < LC_EVENT_COUNT; e++) {
                    const struct row *want = &table[s][e];
                    lc_t lc = { .state = (lc_state_t)s, .budget = budget, .attempts = attempts };
                    lc_step_t r = lc_step(&lc, (lc_event_t)e);

                    snprintf(t_context, sizeof t_context, "state %s, event %s, attempts %u of %u",
                             lc_state_name((lc_state_t)s), lc_event_name((lc_event_t)e), attempts, budget);
                    T_CHECK(r.from == (lc_state_t)s);
                    T_CHECK(r.to == lc.state);
                    if (want->to == LC_STATE_COUNT) {
                        /* Not in the table: refused, and nothing changed. */
                        T_CHECK(!r.valid);
                        T_CHECK(r.actions == 0);
                        T_CHECK(lc.state == (lc_state_t)s);
                        T_CHECK(lc.attempts == attempts);
                        T_CHECK(lc.budget == budget);
                        continue;
                    }
                    if (budget == 1 && attempts == 0) {
                        listed++;
                    }
                    T_CHECK(r.valid);
                    T_CHECK(lc.budget == budget);
                    if (s == LC_DOWN && e == LC_EV_START && attempts >= budget) {
                        /* The second row for this pair: the budget is used up. */
                        T_CHECK(lc.state == LC_FAILED);
                        T_CHECK(r.actions == LC_ACT_GAVE_UP);
                        T_CHECK(lc.attempts == attempts);
                        continue;
                    }
                    T_CHECK(lc.state == want->to);
                    T_CHECK(r.actions == want->actions);
                    if (s == LC_DOWN && e == LC_EV_START) {
                        T_CHECK(lc.attempts == attempts + 1);
                    } else if (e == LC_EV_PROVED || e == LC_EV_RESET) {
                        T_CHECK(lc.attempts == 0);
                    } else {
                        T_CHECK(lc.attempts == attempts);
                    }
                }
            }
        }
    }
    t_context[0] = '\0';
    /* Twelve pairs can happen; the other 51 of the 63 are refused. */
    T_CHECK(listed == 12);
}

static lc_state_t step_to(lc_t *lc, lc_event_t ev)
{
    lc_step_t r = lc_step(lc, ev);

    T_CHECK(r.valid);
    return lc->state;
}

/* A promoted replica gives the decided answer of a request. */
static void proves_itself(lc_t *lc)
{
    T_CHECK(step_to(lc, LC_EV_PROVED) == LC_HEALTHY);
    T_CHECK(lc->attempts == 0);
}

/* A promoted replica is found faulty and goes: back to DOWN. */
static void fails_and_goes(lc_t *lc)
{
    T_CHECK(step_to(lc, LC_EV_FAULT) == LC_FAULTY);
    T_CHECK(step_to(lc, LC_EV_GONE) == LC_DOWN);
}

/* One start that fails before the replica is promoted: back to DOWN. */
static void failed_start(lc_t *lc)
{
    T_CHECK(step_to(lc, LC_EV_START) == LC_RESTARTING);
    T_CHECK(step_to(lc, LC_EV_FAULT) == LC_FAULTY);
    T_CHECK(step_to(lc, LC_EV_GONE) == LC_DOWN);
}

static void good_start(lc_t *lc)
{
    T_CHECK(step_to(lc, LC_EV_START) == LC_RESTARTING);
    T_CHECK(step_to(lc, LC_EV_CONNECTED) == LC_RESYNCING);
    T_CHECK(step_to(lc, LC_EV_RESYNC_OK) == LC_HEALTHY);
}

static void test_budget(void)
{
    lc_t lc;
    lc_step_t r;

    snprintf(t_context, sizeof t_context, "budget: the default of 5");
    lc_init(&lc, 5);
    T_CHECK(lc.state == LC_DOWN && lc.attempts == 0 && lc.budget == 5);

    /* The first start of the group counts. The promotion gives nothing back; a right answer gives it all back. */
    good_start(&lc);
    T_CHECK(lc.attempts == 1);
    proves_itself(&lc);

    /* The replica fails; five restarts in a row fail too. The sixth START gives up. */
    fails_and_goes(&lc);
    for (unsigned i = 1; i <= 5; i++) {
        failed_start(&lc);
        T_CHECK(lc.attempts == i);
    }
    r = lc_step(&lc, LC_EV_START);
    T_CHECK(r.valid && lc.state == LC_FAILED && r.actions == LC_ACT_GAVE_UP);

    /* FAILED stays FAILED whatever else arrives. */
    for (int e = 0; e < LC_EVENT_COUNT; e++) {
        if (e != LC_EV_RESET) {
            r = lc_step(&lc, (lc_event_t)e);
            T_CHECK(!r.valid && lc.state == LC_FAILED);
        }
    }
    /* An operator reset gives the whole budget back. */
    T_CHECK(step_to(&lc, LC_EV_RESET) == LC_DOWN);
    T_CHECK(lc.attempts == 0);
    for (unsigned i = 1; i <= 5; i++) {
        failed_start(&lc);
    }
    r = lc_step(&lc, LC_EV_START);
    T_CHECK(lc.state == LC_FAILED);

    /* Four failures, a start that proves itself, four failures again: never FAILED, because it is "in a row". */
    snprintf(t_context, sizeof t_context, "budget: a replica that proves itself in between");
    lc_init(&lc, 5);
    for (int round = 0; round < 3; round++) {
        for (int i = 0; i < 4; i++) {
            failed_start(&lc);
        }
        good_start(&lc);
        T_CHECK(lc.attempts == 5);
        proves_itself(&lc);
        fails_and_goes(&lc);
    }

    /*
     * A replica that is promoted every time and found faulty every time before it has given one right
     * answer: every start counts, and the sixth START gives up. With a budget that a promotion refilled,
     * this slot would be restarted for ever.
     */
    snprintf(t_context, sizeof t_context, "budget: promoted every time, never right");
    lc_init(&lc, 5);
    for (unsigned i = 1; i <= 5; i++) {
        good_start(&lc);
        T_CHECK(lc.attempts == i);
        fails_and_goes(&lc);
    }
    r = lc_step(&lc, LC_EV_START);
    T_CHECK(r.valid && lc.state == LC_FAILED && r.actions == LC_ACT_GAVE_UP);

    /* Only a replica in the voting set and not under suspicion can prove itself. */
    snprintf(t_context, sizeof t_context, "budget: who can prove itself");
    lc_init(&lc, 5);
    for (int s = 0; s < LC_STATE_COUNT; s++) {
        lc.state = (lc_state_t)s;
        lc.attempts = 3;
        r = lc_step(&lc, LC_EV_PROVED);
        T_CHECK(r.valid == (s == LC_HEALTHY));
        T_CHECK(lc.attempts == (s == LC_HEALTHY ? 0u : 3u));
    }

    /* A start that connects but fails in the resync counts as a failed start too. */
    snprintf(t_context, sizeof t_context, "budget: failures in the resync");
    lc_init(&lc, 2);
    for (int i = 0; i < 2; i++) {
        T_CHECK(step_to(&lc, LC_EV_START) == LC_RESTARTING);
        T_CHECK(step_to(&lc, LC_EV_CONNECTED) == LC_RESYNCING);
        T_CHECK(step_to(&lc, LC_EV_FAULT) == LC_FAULTY);
        T_CHECK(step_to(&lc, LC_EV_GONE) == LC_DOWN);
    }
    r = lc_step(&lc, LC_EV_START);
    T_CHECK(lc.state == LC_FAILED);

    /* Being SUSPECT and cleared again costs nothing. */
    snprintf(t_context, sizeof t_context, "budget: suspect and cleared");
    lc_init(&lc, 1);
    good_start(&lc);
    proves_itself(&lc);
    T_CHECK(step_to(&lc, LC_EV_SUSPECT) == LC_SUSPECT);
    T_CHECK(lc_votes(lc.state));
    T_CHECK(step_to(&lc, LC_EV_CLEARED) == LC_HEALTHY);
    T_CHECK(lc.attempts == 0);
    t_context[0] = '\0';
}

static void test_names(void)
{
    for (int a = 0; a < LC_STATE_COUNT; a++) {
        T_CHECK(strcmp(lc_state_name((lc_state_t)a), "?") != 0);
        T_CHECK(lc_votes((lc_state_t)a) == (a == LC_HEALTHY || a == LC_SUSPECT));
        for (int b = a + 1; b < LC_STATE_COUNT; b++) {
            T_CHECK(strcmp(lc_state_name((lc_state_t)a), lc_state_name((lc_state_t)b)) != 0);
        }
    }
    for (int a = 0; a < LC_EVENT_COUNT; a++) {
        T_CHECK(strcmp(lc_event_name((lc_event_t)a), "?") != 0);
        for (int b = a + 1; b < LC_EVENT_COUNT; b++) {
            T_CHECK(strcmp(lc_event_name((lc_event_t)a), lc_event_name((lc_event_t)b)) != 0);
        }
    }
    T_CHECK(strcmp(lc_state_name(LC_STATE_COUNT), "?") == 0);
    T_CHECK(strcmp(lc_event_name(LC_EVENT_COUNT), "?") == 0);
}

/* What the proxy would have done with the actions so far. */
struct model {
    bool     process; /* a process was spawned and its death has not been confirmed */
    bool     voting;  /* the slot is in the voting set */
    unsigned starts;  /* SPAWNs since the last PROVED or RESET */
    bool     seen[LC_STATE_COUNT];
};

static unsigned long walk_steps;

/*
 * One step of a walk. Checked every time:
 *   - a refused event changes nothing and asks for nothing
 *   - a new process is only ever ordered when the old one is confirmed gone
 *   - a kill is only ordered for a process that exists
 *   - the slot enters the voting set only by RESYNC_OK from RESYNCING, and
 *     JOINED and LEFT are reported exactly when it enters and leaves
 *   - the budget is given back by PROVED and by RESET and by nothing else,
 *     PROVED is taken only from a slot that is HEALTHY, the number of
 *     starts in a row never passes the budget, and the slot is FAILED only
 *     when the budget is used up
 */
static void walk_step(lc_t *lc, struct model *m, lc_event_t ev)
{
    lc_t before = *lc;
    lc_step_t r = lc_step(lc, ev);

    walk_steps++;
    T_CHECK(r.from == before.state && r.to == lc->state);
    T_CHECK(lc->budget == before.budget);
    if (!r.valid) {
        T_CHECK(lc->state == before.state && lc->attempts == before.attempts && r.actions == 0);
        return;
    }
    if ((r.actions & LC_ACT_SPAWN) != 0) {
        T_CHECK(!m->process);
        T_CHECK(lc->state == LC_RESTARTING);
        m->process = true;
        m->starts++;
    }
    if ((r.actions & LC_ACT_KILL) != 0) {
        T_CHECK(m->process);
        T_CHECK(lc->state == LC_FAULTY);
    }
    if (lc->state == LC_FAULTY && before.state != LC_FAULTY) {
        T_CHECK((r.actions & LC_ACT_KILL) != 0);
    }
    if (ev == LC_EV_GONE) {
        m->process = false;
    }
    if ((r.actions & LC_ACT_JOINED) != 0) {
        T_CHECK(!m->voting && before.state == LC_RESYNCING && ev == LC_EV_RESYNC_OK);
        m->voting = true;
    }
    if (ev == LC_EV_PROVED) {
        T_CHECK(before.state == LC_HEALTHY && lc->state == LC_HEALTHY && r.actions == 0);
        m->starts = 0;
    }
    if ((r.actions & LC_ACT_LEFT) != 0) {
        T_CHECK(m->voting);
        m->voting = false;
    }
    if (ev == LC_EV_RESET) {
        m->starts = 0;
    }
    if ((r.actions & LC_ACT_GAVE_UP) != 0) {
        T_CHECK(lc->state == LC_FAILED && m->starts == lc->budget);
    }
    T_CHECK((lc->state == LC_FAILED) == ((r.actions & LC_ACT_GAVE_UP) != 0) || before.state == LC_FAILED);
    T_CHECK(m->voting == lc_votes(lc->state));
    T_CHECK(m->starts == lc->attempts);
    T_CHECK(lc->attempts <= lc->budget);
    T_CHECK(m->process == (lc->state != LC_DOWN && lc->state != LC_FAILED));
    m->seen[lc->state] = true;
}

static bool seen_all[LC_STATE_COUNT];

static void walk_all(lc_t lc, struct model m, int depth)
{
    for (int s = 0; s < LC_STATE_COUNT; s++) {
        seen_all[s] = seen_all[s] || m.seen[s];
    }
    if (depth == 0) {
        return;
    }
    for (int e = 0; e < LC_EVENT_COUNT; e++) {
        lc_t next = lc;
        struct model nm = m;

        walk_step(&next, &nm, (lc_event_t)e);
        walk_all(next, nm, depth - 1);
    }
}

static void test_walks(void)
{
    uint32_t rnd = 20261124u;

    /* Every sequence of seven events, for budgets 1 and 2. Seven is enough to reach FAILED with either. */
    for (unsigned budget = 1; budget <= 2; budget++) {
        lc_t lc;
        struct model m;

        snprintf(t_context, sizeof t_context, "every sequence of 7 events, budget %u", budget);
        lc_init(&lc, budget);
        memset(&m, 0, sizeof m);
        m.seen[LC_DOWN] = true;
        memset(seen_all, 0, sizeof seen_all);
        walk_all(lc, m, 7);
        for (int s = 0; s < LC_STATE_COUNT; s++) {
            T_CHECK(seen_all[s]); /* the walk reached every state */
        }
    }

    /* Long random sequences for every budget. Events that can happen are picked more often than chance. */
    for (unsigned budget = 1; budget <= BUDGET_MAX; budget++) {
        lc_t lc;
        struct model m;

        snprintf(t_context, sizeof t_context, "random sequence, budget %u", budget);
        lc_init(&lc, budget);
        memset(&m, 0, sizeof m);
        m.seen[LC_DOWN] = true;
        for (int i = 0; i < 200000; i++) {
            lc_event_t ev;

            do {
                rnd = rnd * 1664525u + 1013904223u;
                ev = (lc_event_t)((rnd >> 24) % LC_EVENT_COUNT);
                rnd = rnd * 1664525u + 1013904223u;
            } while (table[lc.state][ev].to == LC_STATE_COUNT && (rnd >> 24) % 4u != 0);
            walk_step(&lc, &m, ev);
        }
        for (int s = 0; s < LC_STATE_COUNT; s++) {
            T_CHECK(m.seen[s]);
        }
    }
    t_context[0] = '\0';
}

int main(void)
{
    test_table();
    test_budget();
    test_names();
    test_walks();
    printf("test_fsm: %lu steps walked beside the model\n", walk_steps);
    return t_report("test_fsm");
}
