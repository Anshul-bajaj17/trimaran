/*
 * Vote core. See vote.h for the interface and PLAN.md section 2.4 for the rules.
 *
 * The whole state of a vote is small, so after every new outcome the decision
 * and all verdicts are worked out again from scratch by settle(). What a call
 * "did" is the difference between the verdicts before and after it.
 */
#include "vote.h"

#include <string.h>

static bool is_value(const vote_outcome_t *o)
{
    return o->kind == VOTE_OUT_REPLY || o->kind == VOTE_OUT_ERROR;
}

bool vote_outcome_equal(const vote_outcome_t *a, const vote_outcome_t *b)
{
    if (!is_value(a) || a->kind != b->kind || a->status != b->status) {
        return false;
    }
    if (a->kind == VOTE_OUT_ERROR) {
        return true;
    }
    if (a->len != b->len) {
        return false;
    }
    return a->len == 0 || memcmp(a->data, b->data, a->len) == 0;
}

static bool has(unsigned mask, int slot)
{
    return (mask & (1u << slot)) != 0;
}

/* Works out the decision, if it is still open, and every verdict. */
static void settle(vote_t *v)
{
    int pending = 0;
    int values = 0;

    for (int i = 0; i < VOTE_SLOTS; i++) {
        if (has(v->expected, i) && !has(v->reported, i)) {
            pending++;
        }
        if (has(v->reported, i) && is_value(&v->out[i])) {
            values++;
        }
    }

    if (v->decision == VOTE_UNDECIDED) {
        for (int i = 0; i < VOTE_SLOTS && v->decision == VOTE_UNDECIDED; i++) {
            for (int j = i + 1; j < VOTE_SLOTS; j++) {
                if (has(v->reported, i) && has(v->reported, j) && vote_outcome_equal(&v->out[i], &v->out[j])) {
                    v->decision = VOTE_DECIDED;
                    v->winner = i;
                    break;
                }
            }
        }
    }
    if (v->decision == VOTE_UNDECIDED) {
        /* Two equal values can still appear if two replicas are pending, or one is and a value waits. */
        bool possible = pending >= 2 || (pending >= 1 && values >= 1);
        if (!possible) {
            v->decision = VOTE_NO_MAJORITY;
        }
    }

    for (int i = 0; i < VOTE_SLOTS; i++) {
        if (!has(v->expected, i)) {
            v->verdict[i] = VOTE_V_NOT_VOTING;
        } else if (!has(v->reported, i)) {
            v->verdict[i] = VOTE_V_PENDING;
        } else if (!is_value(&v->out[i])) {
            v->verdict[i] = VOTE_V_FAULTY;
        } else if (v->decision == VOTE_DECIDED) {
            v->verdict[i] = vote_outcome_equal(&v->out[i], &v->out[v->winner]) ? VOTE_V_AGREED : VOTE_V_FAULTY;
        } else if (values < 2) {
            v->verdict[i] = VOTE_V_UNCONFIRMED;
        } else {
            /* Another value exists and differs from this one, or the vote would be decided. */
            v->verdict[i] = v->decision == VOTE_NO_MAJORITY ? VOTE_V_FAULTY : VOTE_V_SUSPECT;
        }
    }
}

static vote_result_t snapshot(const vote_t *v, bool accepted)
{
    vote_result_t r = {
        .accepted = accepted,
        .decision = v->decision,
        .closed = v->reported == v->expected,
        .winner = v->winner,
    };
    return r;
}

/* Runs settle() and reports what changed against the state before it. */
static vote_result_t settle_and_diff(vote_t *v)
{
    vote_decision_t before = v->decision;
    vote_verdict_t old[VOTE_SLOTS];
    vote_result_t r;

    memcpy(old, v->verdict, sizeof old);
    settle(v);
    r = snapshot(v, true);
    r.decided_now = before == VOTE_UNDECIDED && v->decision == VOTE_DECIDED;
    r.no_majority_now = before == VOTE_UNDECIDED && v->decision == VOTE_NO_MAJORITY;
    for (int i = 0; i < VOTE_SLOTS; i++) {
        unsigned bit = 1u << i;
        if (v->verdict[i] == VOTE_V_FAULTY && old[i] != VOTE_V_FAULTY) {
            r.faulty_now |= bit;
        }
        if (v->verdict[i] == VOTE_V_SUSPECT && old[i] != VOTE_V_SUSPECT) {
            r.suspect_now |= bit;
        }
        if (v->verdict[i] == VOTE_V_AGREED && old[i] == VOTE_V_SUSPECT) {
            r.cleared_now |= bit;
        }
    }
    return r;
}

vote_result_t vote_init(vote_t *v, unsigned expected_mask)
{
    memset(v, 0, sizeof *v);
    v->expected = expected_mask & ((1u << VOTE_SLOTS) - 1u);
    v->decision = VOTE_UNDECIDED;
    v->winner = -1;
    for (int i = 0; i < VOTE_SLOTS; i++) {
        v->verdict[i] = has(v->expected, i) ? VOTE_V_PENDING : VOTE_V_NOT_VOTING;
    }
    return settle_and_diff(v);
}

vote_result_t vote_add(vote_t *v, int slot, const vote_outcome_t *outcome)
{
    if (slot < 0 || slot >= VOTE_SLOTS || !has(v->expected, slot) || has(v->reported, slot)
        || outcome == NULL
        || (outcome->kind != VOTE_OUT_REPLY && outcome->kind != VOTE_OUT_ERROR && outcome->kind != VOTE_OUT_FAIL)) {
        return snapshot(v, false);
    }
    v->out[slot] = *outcome;
    v->reported |= 1u << slot;
    return settle_and_diff(v);
}

vote_result_t vote_deadline(vote_t *v, int64_t reason)
{
    for (int i = 0; i < VOTE_SLOTS; i++) {
        if (has(v->expected, i) && !has(v->reported, i)) {
            v->out[i] = (vote_outcome_t){ .kind = VOTE_OUT_FAIL, .status = reason };
            v->reported |= 1u << i;
        }
    }
    return settle_and_diff(v);
}
