/*
 * Host unit test for what a proxy that runs with -k decides at its start (src/core/takeover.c; PLAN.md
 * 13.13.2): every combination of what the record says and of what the survivors answered, against an
 * oracle written separately, and the properties that must hold in every case.
 */
#include "test.h"
#include "takeover.h"

#include <string.h>

/* The oracle for the vote: count, for each digest value that was given, how many survivors gave it. */
static unsigned oracle_vote(const tk_survivor_t s[TK_SLOTS], uint64_t *digest)
{
    static const uint64_t values[3] = { 0xA, 0xB, 0xC };

    for (int v = 0; v < 3; v++) {
        unsigned mask = 0;
        unsigned n = 0;

        for (int i = 0; i < TK_SLOTS; i++) {
            if (s[i].found && s[i].answered && s[i].digest == values[v]) {
                mask |= 1u << i;
                n++;
            }
        }
        if (n >= 2) {
            *digest = values[v];
            return mask;
        }
    }
    return 0;
}

int main(void)
{
    static const uint64_t values[3] = { 0xA, 0xB, 0xC };
    unsigned taken = 0, refused = 0;

    /* The start: what the record says. */
    for (unsigned budget = 1; budget <= 6; budget++) {
        for (unsigned starts = 0; starts <= 8; starts++) {
            snprintf(t_context, sizeof t_context, "starts=%u budget=%u", starts, budget);
            /* FORMING never reads a survivor; neither does a group that never was, or one that was ended. */
            T_CHECK(tk_start(TK_NONE, starts, budget) == TK_START_FORM);
            T_CHECK(tk_start(TK_FORMING, starts, budget) == TK_START_FORM);
            T_CHECK(tk_start(TK_ENDED, starts, budget) == TK_START_FORM);
            /* A latch always means SAFE_STOP. */
            T_CHECK(tk_start(TK_SAFE_STOP, starts, budget) == TK_START_SAFE_STOP);
            /* A group that was serving is read, unless the proxy has been started too often in a row. */
            T_CHECK(tk_start(TK_SERVING, starts, budget) == (starts >= budget ? TK_START_BUDGET : TK_START_READ));
            T_CHECK(tk_start(TK_TAKEOVER, starts, budget) == (starts >= budget ? TK_START_BUDGET : TK_START_READ));
            /* And is never formed anew by the proxy itself. */
            T_CHECK(tk_start(TK_SERVING, starts, budget) != TK_START_FORM);
            T_CHECK(tk_start(TK_TAKEOVER, starts, budget) != TK_START_FORM);
        }
    }
    /* The default budget: the sixth start in a row latches, the first five do not. */
    for (unsigned starts = 0; starts < 5; starts++) {
        T_CHECK(tk_start(TK_SERVING, starts, 5) == TK_START_READ);
    }
    T_CHECK(tk_start(TK_SERVING, 5, 5) == TK_START_BUDGET);

    /* The vote: each slot absent, found and silent, or found with one of three digests. */
    for (unsigned code = 0; code < 5u * 5u * 5u; code++) {
        tk_survivor_t s[TK_SLOTS];
        uint64_t want_digest = 0, got_digest = 0xDEAD;
        unsigned c = code, want, got, equal_pairs = 0, answered = 0;

        memset(s, 0, sizeof s);
        for (int i = 0; i < TK_SLOTS; i++) {
            unsigned k = c % 5u;

            c /= 5u;
            s[i].found = k >= 1;
            s[i].answered = k >= 2;
            s[i].digest = k >= 2 ? values[k - 2u] : values[i]; /* a value that must not be looked at */
            if (k == 1) {
                s[i].digest = values[0]; /* found, did not answer: its field says A, and must not count as A */
            }
            answered += s[i].answered ? 1u : 0u;
        }
        snprintf(t_context, sizeof t_context, "survivors %u %u %u", code % 5u, code / 5u % 5u, code / 25u);
        want = oracle_vote(s, &want_digest);
        got = tk_vote(s, &got_digest);
        T_CHECK(got == want);
        if (want != 0) {
            T_CHECK(got_digest == want_digest);
            taken++;
        } else {
            refused++;
        }
        /* Never a take-over without two equal digests. */
        for (int i = 0; i < TK_SLOTS; i++) {
            for (int j = i + 1; j < TK_SLOTS; j++) {
                if (s[i].found && s[i].answered && s[j].found && s[j].answered && s[i].digest == s[j].digest) {
                    equal_pairs++;
                }
            }
        }
        T_CHECK((got != 0) == (equal_pairs > 0));
        T_CHECK(got == 0 || answered >= 2);
        /* Every slot in the answer answered, and holds the agreed digest; no slot that holds it is left out. */
        for (int i = 0; i < TK_SLOTS; i++) {
            bool in = (got & (1u << i)) != 0;

            T_CHECK(!in || (s[i].found && s[i].answered && s[i].digest == got_digest));
            T_CHECK(got == 0 || in || !(s[i].found && s[i].answered && s[i].digest == got_digest));
        }
        T_CHECK(got <= 7u && got != 1u && got != 2u && got != 4u);
    }
    t_context[0] = '\0';
    T_CHECK(taken > 0 && refused > 0);
    /* A survivor that was not found does not vote, whatever its fields say. */
    {
        tk_survivor_t s[TK_SLOTS] = { { false, true, 0xA }, { true, true, 0xA }, { true, false, 0xA } };
        uint64_t d = 0;

        T_CHECK(tk_vote(s, &d) == 0);
    }
    return t_report("test_takeover");
}
