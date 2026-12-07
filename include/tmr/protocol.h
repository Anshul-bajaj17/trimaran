/*
 * The control messages the proxy sends to a replica. PLAN.md section 2.9.
 *
 * They are used only for the state contract: a service that keeps state
 * links libtmr_replica (tmr/replica.h), which answers them. Client requests
 * are never looked into and have no format of their own here.
 *
 * A control message is a fixed header, followed for SET_STATE by the state.
 *
 *   op         sent                      answered with
 *   PING       header                    status 0 and a struct tmr_ctl_pong
 *   GET_STATE  header                    status = length of the state, and the state
 *   SET_STATE  header, then len bytes    status 0, or an error number
 *   DIGEST     header                    status 0 and a 64-bit digest of the state
 *
 * The library answers with an error number through MsgError(). EMSGSIZE: the
 * state is longer than TMR_STATE_MAX. EBADMSG: fewer bytes arrived than the
 * header announced. EINVAL: a header field that must be zero is not.
 * ENOSYS: an op this version does not know.
 *
 * The PING answer carries the magic number, so that it cannot be produced
 * by a service that knows nothing of this protocol and happens to answer
 * every message with status 0.
 *
 * Pure C11: no QNX headers, so the proxy, the library and host tests share it.
 */
#ifndef TMR_PROTOCOL_H
#define TMR_PROTOCOL_H

#include <stdint.h>

#define TMR_CTL_TYPE    0x7A52u     /* first 16 bits of a control message; above _IO_MAX (0x1FF) */
#define TMR_CTL_MAGIC   0x544D5243u /* "TMRC" */
#define TMR_CTL_VERSION 1u

#define TMR_CTL_PING      1u
#define TMR_CTL_GET_STATE 2u
#define TMR_CTL_SET_STATE 3u
#define TMR_CTL_DIGEST    4u
#define TMR_CTL_KEEP      5u /* from the proxy that runs with -k, once, after PING: answer GET_STATE and DIGEST
                              from a process with this proxy's security type too (PLAN.md 13.13) */

#define TMR_STATE_MAX 65536u /* largest state, bytes: it travels in one message (PLAN 3.3) */

struct tmr_ctl_hdr {  /* fixed-width, fully initialised, no padding */
    uint16_t type;     /* TMR_CTL_TYPE */
    uint16_t op;       /* TMR_CTL_* */
    uint32_t magic;    /* TMR_CTL_MAGIC */
    uint32_t len;      /* bytes that follow the header: the state for SET_STATE, otherwise 0 */
    uint32_t reserved; /* 0 */
};

struct tmr_ctl_pong { /* the answer to PING */
    uint32_t magic;     /* TMR_CTL_MAGIC */
    uint32_t version;   /* TMR_CTL_VERSION */
    uint32_t state_max; /* the largest state this replica can give or take */
    uint32_t reserved;  /* 0 */
};

_Static_assert(sizeof(struct tmr_ctl_hdr) == 16, "tmr_ctl_hdr must have no padding");
_Static_assert(sizeof(struct tmr_ctl_pong) == 16, "tmr_ctl_pong must have no padding");

#endif
