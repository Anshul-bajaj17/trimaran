/*
 * libtmr_replica: what a service that keeps state does so that tmr_proxy
 * can bring a restarted replica back into the group. PLAN.md sections 2.9
 * and 3.
 *
 * The service stays an ordinary QNX server. It adds two functions that
 * give and take its state, and one call in its receive loop:
 *
 *     static const tmr_replica_ops_t ops = { my_get_state, my_set_state, &my_state, 0 };
 *     ...
 *     rcvid = MsgReceive(chid, &msg, sizeof msg, &info);
 *     if (rcvid > 0 && tmr_replica_filter(&ops, rcvid, &msg, (size_t)info.msglen)) {
 *         continue;        // it has been answered here
 *     }
 *     ... handle the service's own messages as before ...
 *
 * What the two functions must guarantee:
 *
 *   get_state  writes the state to buf if it fits into cap bytes, and
 *              returns its length whether it fits or not. The bytes must be
 *              canonical: two replicas that hold the same state produce the
 *              same bytes, padding included. It must not change the state.
 *   set_state  replaces the state with the len bytes at buf and returns 0,
 *              or returns an error number and leaves the state as it was.
 *              After a successful set_state, get_state must return exactly
 *              the bytes that were set; the proxy checks that.
 *
 * The state must fit into TMR_STATE_MAX bytes (tmr/protocol.h). The library
 * is for a service that handles one message at a time: it keeps one buffer
 * and is not reentrant.
 *
 * Who is answered. A replica has one client, the proxy that started it. But
 * the library does not assume that only the proxy opens the name a replica
 * registers, and a message sent to it directly is not voted on: a SET_STATE
 * sent to each of the three names would change all three states alike, and
 * the vote would agree with the result. So the filter reads, for every
 * message, which process sent it (MsgInfo()), and lets a message
 * through only if that is the process that started this one (getppid(),
 * taken at the first message). Every other sender is answered with EPERM,
 * whether it sent a control message or one of the service's own requests.
 * The call must therefore be made for every message, before the service
 * looks at it. Pulses do not pass through it: a service that acts on pulses
 * has to check their sender itself.
 *
 * A service that is run on its own, without a proxy, sets any_sender. Its
 * own requests are then answered to whoever sends, as any unprotected
 * server's are. Its control messages are not: PING, GET_STATE, SET_STATE
 * and DIGEST are taken from the process that started it and from nobody
 * else, with any_sender or without (decided on 25 November 2026). Whoever
 * may set a service's state is the one process that started it.
 */
#ifndef TMR_REPLICA_H
#define TMR_REPLICA_H

#include <stddef.h>
#include <sys/neutrino.h>

typedef struct {
    size_t (*get_state)(void *ctx, void *buf, size_t cap);
    int    (*set_state)(void *ctx, const void *buf, size_t len);
    void   *ctx;        /* passed to both */
    int     any_sender; /* 0: answer only the process that started this one. Not 0: answer every sender's own requests; control messages still come from that process only */
} tmr_replica_ops_t;

/*
 * msg and len are what MsgReceive() put into the service's buffer; the
 * buffer may be smaller than the message. Returns 1 if the message has been
 * answered here and the service must not reply to it: it was one of the
 * proxy's control messages, or it did not come from the proxy and was
 * refused with EPERM. Returns 0, and does nothing, for a message of the
 * service's own that the service is to handle.
 */
int tmr_replica_filter(const tmr_replica_ops_t *ops, rcvid_t rcvid, const void *msg, size_t len);

#endif
