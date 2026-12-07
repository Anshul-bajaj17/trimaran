/*
 * Vote core: decides one request from the outcomes of up to three replicas.
 *
 * Pure C11 with no QNX headers, so it is unit-tested on the build host
 * (tests/host/test_vote.c). The rules are PLAN.md section 2.4. The guarantee
 * this file exists to uphold: a value is decided only when two replicas
 * reported it identically.
 *
 * Use: vote_init() with the set of healthy replicas, then vote_add() once per
 * replica as its outcome arrives, and vote_deadline() if some never arrive.
 * Each call returns what it changed.
 */
#ifndef TMR_VOTE_H
#define TMR_VOTE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define VOTE_SLOTS 3

typedef enum {
    VOTE_OUT_NONE = 0, /* nothing reported yet */
    VOTE_OUT_REPLY,    /* the replica replied: a status and reply bytes */
    VOTE_OUT_ERROR,    /* the replica answered with an error number */
    VOTE_OUT_FAIL      /* the send failed or the deadline passed; equal to nothing, not even another FAIL */
} vote_kind_t;

typedef struct {
    vote_kind_t kind;
    int64_t     status; /* REPLY: status. ERROR: error number. FAIL: reason, used for logging only */
    const void *data;   /* REPLY: reply bytes. Must stay valid for as long as the vote is used */
    size_t      len;    /* REPLY: number of reply bytes */
} vote_outcome_t;

typedef enum {
    VOTE_UNDECIDED = 0,
    VOTE_DECIDED,    /* two replicas reported the same outcome */
    VOTE_NO_MAJORITY /* two equal outcomes can no longer happen */
} vote_decision_t;

typedef enum {
    VOTE_V_NOT_VOTING = 0, /* the slot is not in the voting set */
    VOTE_V_PENDING,        /* nothing reported yet */
    VOTE_V_UNCONFIRMED,    /* reported a value that nothing has confirmed or contradicted */
    VOTE_V_SUSPECT,        /* its value differs from the only other value so far; the third decides */
    VOTE_V_AGREED,         /* reported the decided value */
    VOTE_V_FAULTY          /* failed, contradicted the decision, or was in a split that got no majority */
} vote_verdict_t;

typedef struct {
    unsigned        expected; /* bit i set: slot i is in the voting set */
    unsigned        reported; /* bit i set: slot i has an outcome */
    vote_outcome_t  out[VOTE_SLOTS];
    vote_verdict_t  verdict[VOTE_SLOTS];
    vote_decision_t decision;
    int             winner;   /* a slot that holds the decided outcome, or -1 */
} vote_t;

/* What one call did. */
typedef struct {
    bool            accepted;        /* false: the call was invalid and changed nothing */
    vote_decision_t decision;        /* the decision after the call */
    bool            decided_now;     /* this call decided: answer the client with out[winner] */
    bool            no_majority_now; /* this call ruled a majority out: refuse the request */
    bool            closed;          /* every replica in the voting set has an outcome */
    int             winner;
    unsigned        faulty_now;      /* slots this call marked FAULTY */
    unsigned        suspect_now;     /* slots this call marked SUSPECT */
    unsigned        cleared_now;     /* suspects this call confirmed as AGREED */
} vote_result_t;

/* True if both are REPLY or both ERROR, with the same status and, for REPLY, the same bytes. */
bool vote_outcome_equal(const vote_outcome_t *a, const vote_outcome_t *b);

/*
 * Starts a vote. expected_mask has bit i set for each slot in the voting set.
 * With fewer than two slots no decision is possible and the result says so.
 */
vote_result_t vote_init(vote_t *v, unsigned expected_mask);

/*
 * Records the outcome of one replica. Invalid calls change nothing and return
 * accepted == false: a slot outside the voting set, a second outcome for the
 * same slot, or an outcome of kind VOTE_OUT_NONE.
 */
vote_result_t vote_add(vote_t *v, int slot, const vote_outcome_t *outcome);

/* The deadline passed: every replica that has not reported gets a FAIL outcome with this reason. */
vote_result_t vote_deadline(vote_t *v, int64_t reason);

#endif
