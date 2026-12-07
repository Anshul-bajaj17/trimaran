/*
 * Message format of the toy counter service (PLAN.md section 5).
 *
 * Fixed-width fields and no padding, so three replicas that hold the same
 * total produce replies that are identical byte for byte.
 */
#ifndef TMR_COUNTER_H
#define TMR_COUNTER_H

#include <stdint.h>

#define COUNTER_MSG_TYPE 0x0300u /* above _IO_MAX (0x1FF); counter_svc answers types up to _IO_MAX with ENOSYS */

#define COUNTER_OP_ADD  1u /* total += delta, wrapping at 2^64. Reply: the new total */
#define COUNTER_OP_GET  2u /* Reply: the total */
#define COUNTER_OP_PRIO 3u /* Reply: the priority the service thread is running this request at (test S8) */
#define COUNTER_OP_MIX  4u /* Reply: counter_mix(delta). Reads and changes nothing the service holds */
#define COUNTER_OP_NAP  5u /* Reply: the total, after delta milliseconds. Changes nothing. For tests that need a slow request */

typedef struct {
    uint16_t type;  /* COUNTER_MSG_TYPE */
    uint16_t op;    /* COUNTER_OP_* */
    uint32_t zero;  /* must be 0 */
    uint64_t delta; /* ADD, MIX and NAP */
} counter_req_t;

typedef struct {
    uint64_t total;
} counter_rep_t;

_Static_assert(sizeof(counter_req_t) == 16, "counter_req_t must have no padding");
_Static_assert(sizeof(counter_rep_t) == 8, "counter_rep_t must have no padding");

/*
 * Errors, delivered with MsgError(): EINVAL for a short message, a wrong
 * type, a non-zero "zero" field, an unknown op or a NAP of more than ten
 * seconds.
 */

/*
 * The answer to MIX: a fixed scrambling of its argument (the finishing steps
 * of the splitmix64 generator). The answer depends on the request alone, so
 * a service that is only ever asked this keeps no state between requests.
 * The tests of restart use it: a fresh replica of the service answers MIX
 * exactly as an old one does, which is not true of ADD.
 */
static inline uint64_t counter_mix(uint64_t x)
{
    x ^= x >> 30;
    x *= 0xBF58476D1CE4E5B9ull;
    x ^= x >> 27;
    x *= 0x94D049BB133111EBull;
    x ^= x >> 31;
    return x;
}

#endif
