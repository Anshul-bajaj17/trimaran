/*
 * Host unit tests for the vote core (src/core/vote.c). PLAN.md section 7.1.
 *
 * Part 1 walks the rule table of PLAN.md 2.4 row by row, so each rule has a
 * test a person can read.
 *
 * Part 2 is exhaustive. Each replica in the voting set does one of seven
 * things with a request: answers A, B or C, answers error 1 or error 2,
 * fails, or never reports. Every combination is run in every arrival order,
 * for the voting set of three and for each voting set of two, and a deadline
 * ends the vote when a replica is missing. After every step the vote core is
 * compared with an oracle that works on the symbols alone and finds out by
 * brute force whether a majority is still possible.
 */
#include "test.h"
#include "vote.h"

#include <string.h>

enum sym { SYM_A, SYM_B, SYM_C, SYM_ERR1, SYM_ERR2, SYM_FAIL, SYM_MISSING, SYM_COUNT };

static const char *const sym_name[SYM_COUNT] = { "A", "B", "C", "ERR1", "ERR2", "FAIL", "missing" };

static bool sym_is_value(enum sym s)
{
    return s <= SYM_ERR2;
}

/*
 * Reply bytes, one copy per slot, so that equal values never share an
 * address: the vote must compare bytes, not pointers.
 *   A = status 0, bytes 1 2 3 4
 *   B = status 0, bytes 1 2 3 5     same status as A, different bytes
 *   C = status 7, bytes 1 2 3 4     same bytes as A, different status
 */
static uint8_t bytes_1234[VOTE_SLOTS][4];
static uint8_t bytes_1235[VOTE_SLOTS][4];

static void init_bytes(void)
{
    for (int s = 0; s < VOTE_SLOTS; s++) {
        const uint8_t a[4] = { 1, 2, 3, 4 };
        const uint8_t b[4] = { 1, 2, 3, 5 };
        memcpy(bytes_1234[s], a, 4);
        memcpy(bytes_1235[s], b, 4);
    }
}

static vote_outcome_t outcome_of(int slot, enum sym s)
{
    vote_outcome_t o = { .kind = VOTE_OUT_NONE };

    switch (s) {
    case SYM_A:
        o = (vote_outcome_t){ VOTE_OUT_REPLY, 0, bytes_1234[slot], 4 };
        break;
    case SYM_B:
        o = (vote_outcome_t){ VOTE_OUT_REPLY, 0, bytes_1235[slot], 4 };
        break;
    case SYM_C:
        o = (vote_outcome_t){ VOTE_OUT_REPLY, 7, bytes_1234[slot], 4 };
        break;
    case SYM_ERR1:
        o = (vote_outcome_t){ VOTE_OUT_ERROR, 5, NULL, 0 };
        break;
    case SYM_ERR2:
        o = (vote_outcome_t){ VOTE_OUT_ERROR, 22, NULL, 0 };
        break;
    case SYM_FAIL:
        o = (vote_outcome_t){ VOTE_OUT_FAIL, 3, NULL, 0 };
        break;
    default:
        break;
    }
    return o;
}

static bool in(unsigned mask, int slot)
{
    return (mask & (1u << slot)) != 0;
}

static int popcount3(unsigned mask)
{
    return (int)(mask & 1u) + (int)((mask >> 1) & 1u) + (int)((mask >> 2) & 1u);
}

/* ---------- Part 1: the rule table, row by row ---------- */

static void test_outcome_equality(void)
{
    uint8_t x[3] = { 9, 9, 9 };
    uint8_t y[3] = { 9, 9, 9 };
    uint8_t z[3] = { 9, 9, 8 };
    vote_outcome_t rx = { VOTE_OUT_REPLY, 1, x, 3 };
    vote_outcome_t ry = { VOTE_OUT_REPLY, 1, y, 3 };
    vote_outcome_t rz = { VOTE_OUT_REPLY, 1, z, 3 };
    vote_outcome_t rshort = { VOTE_OUT_REPLY, 1, y, 2 };
    vote_outcome_t rstatus = { VOTE_OUT_REPLY, 2, y, 3 };
    vote_outcome_t empty1 = { VOTE_OUT_REPLY, 0, NULL, 0 };
    vote_outcome_t empty2 = { VOTE_OUT_REPLY, 0, x, 0 };
    vote_outcome_t e5 = { VOTE_OUT_ERROR, 5, NULL, 0 };
    vote_outcome_t e5b = { VOTE_OUT_ERROR, 5, NULL, 0 };
    vote_outcome_t e6 = { VOTE_OUT_ERROR, 6, NULL, 0 };
    vote_outcome_t r5 = { VOTE_OUT_REPLY, 5, NULL, 0 };
    vote_outcome_t f1 = { VOTE_OUT_FAIL, 3, NULL, 0 };
    vote_outcome_t f2 = { VOTE_OUT_FAIL, 3, NULL, 0 };
    vote_outcome_t none = { VOTE_OUT_NONE, 0, NULL, 0 };

    strcpy(t_context, "outcome equality");
    T_CHECK(vote_outcome_equal(&rx, &ry));      /* same bytes at different addresses */
    T_CHECK(!vote_outcome_equal(&rx, &rz));     /* one byte differs */
    T_CHECK(!vote_outcome_equal(&rx, &rshort)); /* length differs */
    T_CHECK(!vote_outcome_equal(&rx, &rstatus)); /* status differs */
    T_CHECK(vote_outcome_equal(&empty1, &empty2)); /* empty replies, one with a null pointer */
    T_CHECK(vote_outcome_equal(&e5, &e5b));
    T_CHECK(!vote_outcome_equal(&e5, &e6));
    T_CHECK(!vote_outcome_equal(&e5, &r5));     /* an error is not a reply with the same number */
    T_CHECK(!vote_outcome_equal(&f1, &f2));     /* a failure equals nothing */
    T_CHECK(!vote_outcome_equal(&f1, &f1));     /* not even itself */
    T_CHECK(!vote_outcome_equal(&none, &none));
}

static void test_rule_table(void)
{
    vote_t v;
    vote_result_t r;
    vote_outcome_t o;

    strcpy(t_context, "rule: two equal outcomes decide at once, without the third");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    r = vote_add(&v, 0, &o);
    T_CHECK(r.decision == VOTE_UNDECIDED && !r.decided_now && v.verdict[0] == VOTE_V_UNCONFIRMED);
    o = outcome_of(2, SYM_A);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_DECIDED && r.decided_now && !r.closed);
    T_CHECK(r.winner == 0 || r.winner == 2);
    T_CHECK(v.verdict[0] == VOTE_V_AGREED && v.verdict[2] == VOTE_V_AGREED && v.verdict[1] == VOTE_V_PENDING);
    T_CHECK(r.faulty_now == 0);

    strcpy(t_context, "rule: a later outcome equal to the decision changes nothing and closes the vote");
    o = outcome_of(1, SYM_A);
    r = vote_add(&v, 1, &o);
    T_CHECK(r.decision == VOTE_DECIDED && !r.decided_now && r.closed && r.faulty_now == 0);
    T_CHECK(v.verdict[1] == VOTE_V_AGREED);

    strcpy(t_context, "rule: a later outcome that differs marks that replica faulty");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(1, SYM_A);
    (void)vote_add(&v, 1, &o);
    o = outcome_of(2, SYM_B);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_DECIDED && !r.decided_now && r.closed && r.faulty_now == 4u);

    strcpy(t_context, "rule: a later FAIL marks that replica faulty");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(1, SYM_A);
    (void)vote_add(&v, 1, &o);
    o = outcome_of(2, SYM_FAIL);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_DECIDED && r.closed && r.faulty_now == 4u);

    strcpy(t_context, "rule: a replica missing at the deadline is faulty");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(1, SYM_A);
    (void)vote_add(&v, 1, &o);
    r = vote_deadline(&v, 42);
    T_CHECK(r.decision == VOTE_DECIDED && r.closed && r.faulty_now == 4u);
    T_CHECK(v.out[2].kind == VOTE_OUT_FAIL && v.out[2].status == 42);

    strcpy(t_context, "rule: first two differ, both suspect, the third decides and clears one");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(1, SYM_B);
    r = vote_add(&v, 1, &o);
    T_CHECK(r.decision == VOTE_UNDECIDED && r.suspect_now == 3u && r.faulty_now == 0);
    T_CHECK(v.verdict[0] == VOTE_V_SUSPECT && v.verdict[1] == VOTE_V_SUSPECT);
    o = outcome_of(2, SYM_B);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_DECIDED && r.decided_now && r.closed);
    T_CHECK(r.faulty_now == 1u && r.cleared_now == 2u);
    T_CHECK(v.verdict[0] == VOTE_V_FAULTY && v.verdict[1] == VOTE_V_AGREED && v.verdict[2] == VOTE_V_AGREED);

    strcpy(t_context, "rule: three replicas, no two equal, no majority");
    (void)vote_init(&v, 7u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(1, SYM_B);
    (void)vote_add(&v, 1, &o);
    o = outcome_of(2, SYM_C);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && r.no_majority_now && !r.decided_now && r.closed);
    T_CHECK(r.winner == -1 && r.faulty_now == 7u);

    strcpy(t_context, "rule: voting set of two, both agree");
    (void)vote_init(&v, 5u);
    o = outcome_of(2, SYM_ERR1);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_UNDECIDED);
    o = outcome_of(0, SYM_ERR1);
    r = vote_add(&v, 0, &o);
    T_CHECK(r.decision == VOTE_DECIDED && r.decided_now && r.closed && r.faulty_now == 0);
    T_CHECK(v.verdict[1] == VOTE_V_NOT_VOTING);

    strcpy(t_context, "rule: voting set of two, anything else is no majority");
    (void)vote_init(&v, 5u);
    o = outcome_of(0, SYM_A);
    (void)vote_add(&v, 0, &o);
    o = outcome_of(2, SYM_B);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && r.no_majority_now && r.faulty_now == 5u);
    (void)vote_init(&v, 5u);
    o = outcome_of(0, SYM_FAIL);
    r = vote_add(&v, 0, &o);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && r.no_majority_now && !r.closed && r.faulty_now == 1u);
    o = outcome_of(2, SYM_A);
    r = vote_add(&v, 2, &o);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && !r.no_majority_now && r.closed && r.faulty_now == 0);
    T_CHECK(v.verdict[2] == VOTE_V_UNCONFIRMED);
}

static void test_invalid_calls(void)
{
    vote_t v;
    vote_t before;
    vote_result_t r;
    vote_outcome_t a = outcome_of(0, SYM_A);
    vote_outcome_t none = { VOTE_OUT_NONE, 0, NULL, 0 };

    strcpy(t_context, "invalid calls change nothing");
    (void)vote_init(&v, 3u);
    before = v;
    r = vote_add(&v, 2, &a); /* slot 2 is not in the voting set */
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);
    r = vote_add(&v, -1, &a);
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);
    r = vote_add(&v, VOTE_SLOTS, &a);
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);
    r = vote_add(&v, 0, &none);
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);
    r = vote_add(&v, 0, NULL);
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);

    r = vote_add(&v, 0, &a);
    T_CHECK(r.accepted);
    before = v;
    a = outcome_of(0, SYM_B);
    r = vote_add(&v, 0, &a); /* a second outcome for the same slot */
    T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);

    strcpy(t_context, "a voting set of fewer than two can never decide");
    r = vote_init(&v, 0u);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && r.no_majority_now && r.closed && r.winner == -1);
    r = vote_init(&v, 2u);
    T_CHECK(r.decision == VOTE_NO_MAJORITY && r.no_majority_now && !r.closed);
    a = outcome_of(1, SYM_A);
    r = vote_add(&v, 1, &a);
    T_CHECK(r.accepted && r.decision == VOTE_NO_MAJORITY && !r.decided_now && r.closed);
    T_CHECK(v.verdict[1] == VOTE_V_UNCONFIRMED);
    r = vote_init(&v, 0xF8u); /* bits beyond the three slots are ignored */
    T_CHECK(v.expected == 0u && r.decision == VOTE_NO_MAJORITY);
}

/* ---------- Part 2: every combination in every order, against an oracle ---------- */

struct oracle {
    vote_decision_t decision;
    enum sym        value; /* the decided symbol, when decided */
    vote_verdict_t  verdict[VOTE_SLOTS];
};

/* True if some pair of the given slots holds the same value symbol; *value is that symbol. */
static bool pair_exists(unsigned slots, const enum sym sym[VOTE_SLOTS], enum sym *value)
{
    for (int i = 0; i < VOTE_SLOTS; i++) {
        for (int j = i + 1; j < VOTE_SLOTS; j++) {
            if (in(slots, i) && in(slots, j) && sym_is_value(sym[i]) && sym[i] == sym[j]) {
                *value = sym[i];
                return true;
            }
        }
    }
    return false;
}

/*
 * What the rules say the state must be, given which replicas are in the
 * voting set, which of them the voter has heard from (after a deadline, all
 * of them), and what each one did. "missing" among the heard-from is a
 * failure. Whether a majority is still possible is found by trying every
 * outcome for every replica not heard from yet.
 */
static struct oracle oracle(unsigned expected, unsigned heard, const enum sym sym[VOTE_SLOTS])
{
    struct oracle o = { .decision = VOTE_UNDECIDED, .value = SYM_MISSING };
    enum sym trial[VOTE_SLOTS];
    enum sym ignored;
    int values = 0;

    if (pair_exists(heard, sym, &o.value)) {
        o.decision = VOTE_DECIDED;
    } else {
        bool possible = false;
        int choice[VOTE_SLOTS];

        for (choice[0] = 0; choice[0] < SYM_MISSING; choice[0]++) {
            for (choice[1] = 0; choice[1] < SYM_MISSING; choice[1]++) {
                for (choice[2] = 0; choice[2] < SYM_MISSING; choice[2]++) {
                    for (int i = 0; i < VOTE_SLOTS; i++) {
                        trial[i] = in(heard, i) ? sym[i] : (enum sym)choice[i];
                    }
                    if (pair_exists(expected, trial, &ignored)) {
                        possible = true;
                    }
                }
            }
        }
        if (!possible) {
            o.decision = VOTE_NO_MAJORITY;
        }
    }

    for (int i = 0; i < VOTE_SLOTS; i++) {
        if (in(heard, i) && sym_is_value(sym[i])) {
            values++;
        }
    }
    for (int i = 0; i < VOTE_SLOTS; i++) {
        if (!in(expected, i)) {
            o.verdict[i] = VOTE_V_NOT_VOTING;
        } else if (!in(heard, i)) {
            o.verdict[i] = VOTE_V_PENDING;
        } else if (!sym_is_value(sym[i])) {
            o.verdict[i] = VOTE_V_FAULTY;
        } else if (o.decision == VOTE_DECIDED) {
            o.verdict[i] = sym[i] == o.value ? VOTE_V_AGREED : VOTE_V_FAULTY;
        } else if (values == 1) {
            o.verdict[i] = VOTE_V_UNCONFIRMED;
        } else {
            o.verdict[i] = o.decision == VOTE_NO_MAJORITY ? VOTE_V_FAULTY : VOTE_V_SUSPECT;
        }
    }
    return o;
}

struct run {
    unsigned        expected;
    enum sym        sym[VOTE_SLOTS];
    unsigned        heard;
    struct oracle   prev;       /* oracle state before the current step */
    int             decided_events;
    int             no_majority_events;
    unsigned        faulty_reported; /* union of faulty_now over all steps */
};

/* Compares the vote with the oracle after one step and checks the step's result. */
static void check_step(struct run *run, const vote_t *v, const vote_result_t *r)
{
    struct oracle now = oracle(run->expected, run->heard, run->sym);
    unsigned faulty_now = 0;
    unsigned suspect_now = 0;
    unsigned cleared_now = 0;

    T_CHECK(r->accepted);
    T_CHECK(v->decision == now.decision);
    T_CHECK(r->decision == now.decision);
    T_CHECK(r->closed == (run->heard == run->expected));
    for (int i = 0; i < VOTE_SLOTS; i++) {
        T_CHECK(v->verdict[i] == now.verdict[i]);
        if (now.verdict[i] == VOTE_V_FAULTY && run->prev.verdict[i] != VOTE_V_FAULTY) {
            faulty_now |= 1u << i;
        }
        if (now.verdict[i] == VOTE_V_SUSPECT && run->prev.verdict[i] != VOTE_V_SUSPECT) {
            suspect_now |= 1u << i;
        }
        if (now.verdict[i] == VOTE_V_AGREED && run->prev.verdict[i] == VOTE_V_SUSPECT) {
            cleared_now |= 1u << i;
        }
        /* A faulty verdict is never taken back. */
        T_CHECK(!(run->prev.verdict[i] == VOTE_V_FAULTY && v->verdict[i] != VOTE_V_FAULTY));
    }
    T_CHECK(r->faulty_now == faulty_now);
    T_CHECK(r->suspect_now == suspect_now);
    T_CHECK(r->cleared_now == cleared_now);
    T_CHECK((r->faulty_now & run->faulty_reported) == 0); /* each replica is condemned once */
    run->faulty_reported |= r->faulty_now;

    /* Decided at the moment the second equal outcome arrives, and never changed afterwards. */
    T_CHECK(r->decided_now == (run->prev.decision == VOTE_UNDECIDED && now.decision == VOTE_DECIDED));
    T_CHECK(r->no_majority_now == (run->prev.decision == VOTE_UNDECIDED && now.decision == VOTE_NO_MAJORITY));
    if (run->prev.decision != VOTE_UNDECIDED) {
        T_CHECK(v->decision == run->prev.decision);
    }
    run->decided_events += r->decided_now ? 1 : 0;
    run->no_majority_events += r->no_majority_now ? 1 : 0;

    if (v->decision == VOTE_DECIDED) {
        /* A value is decided only if two replicas reported it; a failure never counts. */
        int same = 0;

        T_CHECK(r->winner == v->winner);
        T_CHECK(v->winner >= 0 && v->winner < VOTE_SLOTS && in(run->heard, v->winner));
        if (v->winner >= 0 && v->winner < VOTE_SLOTS) {
            T_CHECK(run->sym[v->winner] == now.value && sym_is_value(run->sym[v->winner]));
            for (int i = 0; i < VOTE_SLOTS; i++) {
                if (in(run->heard, i) && vote_outcome_equal(&v->out[i], &v->out[v->winner])) {
                    same++;
                }
            }
        }
        T_CHECK(same >= 2);
    } else {
        T_CHECK(v->winner == -1 && r->winner == -1);
    }
    run->prev = now;
}

static unsigned long sequences;

/* Runs one voting set, one assignment of symbols, one arrival order. */
static void run_sequence(unsigned expected, const enum sym sym[VOTE_SLOTS], const int order[], int n)
{
    struct run run = { .expected = expected };
    vote_t v;
    vote_t before;
    vote_result_t r;
    char *p = t_context;
    size_t left = sizeof t_context;
    int w;

    memcpy(run.sym, sym, sizeof run.sym);
    w = snprintf(p, left, "set 0x%x, slots do", expected);
    for (int i = 0; i < VOTE_SLOTS && w > 0 && (size_t)w < left; i++) {
        p += w;
        left -= (size_t)w;
        w = snprintf(p, left, " %s", in(expected, i) ? sym_name[sym[i]] : "-");
    }
    for (int k = 0; k < n && w > 0 && (size_t)w < left; k++) {
        p += w;
        left -= (size_t)w;
        w = snprintf(p, left, "%s%d", k == 0 ? ", arrival order " : ",", order[k]);
    }
    sequences++;

    r = vote_init(&v, expected);
    run.prev = oracle(expected, 0u, sym);
    T_CHECK(r.accepted && r.decision == VOTE_UNDECIDED && !r.closed && r.winner == -1);
    T_CHECK(v.decision == run.prev.decision);

    for (int k = 0; k < n; k++) {
        vote_outcome_t o = outcome_of(order[k], sym[order[k]]);

        r = vote_add(&v, order[k], &o);
        run.heard |= 1u << order[k];
        check_step(&run, &v, &r);
    }
    if (run.heard != expected) {
        r = vote_deadline(&v, 99);
        run.heard = expected;
        check_step(&run, &v, &r);
    }

    /* The vote is closed. Final properties, stated directly from the symbols. */
    T_CHECK(r.closed && v.decision != VOTE_UNDECIDED);
    T_CHECK(run.decided_events == (v.decision == VOTE_DECIDED ? 1 : 0));
    T_CHECK(run.no_majority_events == (v.decision == VOTE_NO_MAJORITY ? 1 : 0));
    {
        unsigned faulty = 0;
        int agreed = 0;

        for (int i = 0; i < VOTE_SLOTS; i++) {
            if (v.verdict[i] == VOTE_V_FAULTY) {
                faulty |= 1u << i;
            }
            if (v.verdict[i] == VOTE_V_AGREED) {
                agreed++;
            }
            if (in(expected, i) && v.decision == VOTE_DECIDED) {
                /* Faulty exactly when it differs from the decision, failed or is missing. */
                bool should = !sym_is_value(sym[i]) || sym[i] != sym[v.winner];
                T_CHECK((v.verdict[i] == VOTE_V_FAULTY) == should);
                T_CHECK((v.verdict[i] == VOTE_V_AGREED) == !should);
            }
            if (in(expected, i) && !sym_is_value(sym[i])) {
                T_CHECK(v.verdict[i] == VOTE_V_FAULTY);
            }
        }
        T_CHECK(run.faulty_reported == faulty);
        T_CHECK(v.decision == VOTE_DECIDED ? agreed >= 2 : agreed == 0);
    }
    if (popcount3(expected) == 2) {
        /* In a voting set of two there is a decision only if both agree. */
        int a = -1;
        int b = -1;

        for (int i = 0; i < VOTE_SLOTS; i++) {
            if (in(expected, i)) {
                if (a < 0) {
                    a = i;
                } else {
                    b = i;
                }
            }
        }
        T_CHECK((v.decision == VOTE_DECIDED) == (sym_is_value(sym[a]) && sym[a] == sym[b]));
    }

    /* An outcome that arrives after the vote has closed is refused and changes nothing. */
    before = v;
    for (int i = 0; i < VOTE_SLOTS; i++) {
        vote_outcome_t late = outcome_of(i, SYM_A);

        r = vote_add(&v, i, &late);
        T_CHECK(!r.accepted && memcmp(&v, &before, sizeof v) == 0);
    }
}

/* Calls run_sequence() for every order of the slots in arrive[0..n-1]. */
static void permute(unsigned expected, const enum sym sym[VOTE_SLOTS], int arrive[], int k, int n)
{
    if (k == n) {
        run_sequence(expected, sym, arrive, n);
        return;
    }
    for (int i = k; i < n; i++) {
        int tmp = arrive[k];

        arrive[k] = arrive[i];
        arrive[i] = tmp;
        permute(expected, sym, arrive, k + 1, n);
        tmp = arrive[k];
        arrive[k] = arrive[i];
        arrive[i] = tmp;
    }
}

static void test_exhaustive(unsigned expected)
{
    int s[VOTE_SLOTS];

    for (s[0] = 0; s[0] < SYM_COUNT; s[0]++) {
        for (s[1] = 0; s[1] < SYM_COUNT; s[1]++) {
            for (s[2] = 0; s[2] < SYM_COUNT; s[2]++) {
                enum sym sym[VOTE_SLOTS];
                int arrive[VOTE_SLOTS];
                int n = 0;
                bool skip = false;

                for (int i = 0; i < VOTE_SLOTS; i++) {
                    sym[i] = (enum sym)s[i];
                    if (!in(expected, i) && s[i] != 0) {
                        skip = true; /* slots outside the set do not multiply the cases */
                    }
                    if (in(expected, i) && sym[i] != SYM_MISSING) {
                        arrive[n++] = i;
                    }
                }
                if (!skip) {
                    permute(expected, sym, arrive, 0, n);
                }
            }
        }
    }
}

int main(void)
{
    init_bytes();
    test_outcome_equality();
    test_rule_table();
    test_invalid_calls();

    test_exhaustive(7u); /* all three replicas */
    test_exhaustive(3u); /* each voting set of two */
    test_exhaustive(5u);
    test_exhaustive(6u);
    t_context[0] = '\0';

    printf("test_vote: %lu generated sequences (outcomes x arrival orders x voting sets)\n", sequences);
    return t_report("test_vote");
}
