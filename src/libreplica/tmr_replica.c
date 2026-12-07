/*
 * libtmr_replica: answers the proxy's control messages for a service that
 * keeps state, and refuses every message that does not come from the proxy.
 * The interface and what the service must guarantee are in
 * include/tmr/replica.h; the messages are in include/tmr/protocol.h.
 */
#include "tmr/replica.h"

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>

#include "digest.h"
#include "tmr/protocol.h"

/* One state at a time: the one being given, or the one being taken. */
static uint8_t state[TMR_STATE_MAX];

/*
 * Did the proxy send this message? The proxy is the process that started
 * this one; who sent the message is what MsgInfo() says, not what the
 * message says. If MsgInfo() fails, or the sender is on another node, the
 * answer is no.
 */
#define FROM_NOBODY 0
#define FROM_READER 1 /* a process with the proxy's security type that is not the proxy; only after TMR_CTL_KEEP */
#define FROM_PROXY  2

/*
 * A proxy that runs with -k says so to what it starts, with the message TMR_CTL_KEEP (PLAN.md 13.13). Only
 * the parent's own message counts: nothing this process inherited, such as its environment, opens the read.
 * When that proxy has died, the proxy that is started after it must read this replica's state, and it is
 * not this process's parent. It is told by its security type, read with MsgInfo() for the sender of a
 * message (type_id), and the type the parent had is remembered from the parent's own messages. This code
 * takes a type of 0 for no type, and then takes nobody for a reader.
 */
static bool keep; /* the parent has sent TMR_CTL_KEEP */

static int from_whom(rcvid_t rcvid)
{
    static pid_t proxy; /* 0 until the first message */
    static uint32_t proxy_type;
    struct _msg_info info;

    if (proxy == 0) {
        proxy = getppid();
    }
    if (MsgInfo(rcvid, &info) == -1 || info.nd != ND_LOCAL_NODE) {
        return FROM_NOBODY;
    }
    if (info.pid == proxy) {
        if (proxy_type == 0) {
            proxy_type = info.type_id;
        }
        return FROM_PROXY;
    }
    return keep && proxy_type != 0 && info.type_id == proxy_type ? FROM_READER : FROM_NOBODY;
}

int tmr_replica_filter(const tmr_replica_ops_t *ops, rcvid_t rcvid, const void *msg, size_t len)
{
    struct tmr_ctl_hdr hdr;
    size_t n;

    bool ctl = false;

    if (len >= sizeof hdr) {
        memcpy(&hdr, msg, sizeof hdr);
        ctl = hdr.type == TMR_CTL_TYPE && hdr.magic == TMR_CTL_MAGIC;
    }
    /*
     * Before anything else, and for every message: a replica answers its proxy and nobody else.
     * any_sender opens the service's own requests to everybody; a control message is taken from
     * the parent only, whatever any_sender says.
     */
    if (ctl || !ops->any_sender) {
        int who = from_whom(rcvid);

        /* A reader may ask for the state and for its digest. It may change nothing and ask for nothing else. */
        if (who != FROM_PROXY
            && !(who == FROM_READER && ctl && (hdr.op == TMR_CTL_GET_STATE || hdr.op == TMR_CTL_DIGEST))) {
            (void)MsgError(rcvid, EPERM);
            return 1;
        }
    }
    if (!ctl) {
        return 0;
    }
    if (hdr.reserved != 0 || (hdr.op != TMR_CTL_SET_STATE && hdr.len != 0)) {
        (void)MsgError(rcvid, EINVAL);
        return 1;
    }

    switch (hdr.op) {
    case TMR_CTL_PING: {
        struct tmr_ctl_pong pong = { TMR_CTL_MAGIC, TMR_CTL_VERSION, TMR_STATE_MAX, 0 };

        (void)MsgReply(rcvid, 0, &pong, sizeof pong);
        break;
    }
    case TMR_CTL_GET_STATE:
        n = ops->get_state(ops->ctx, state, sizeof state);
        if (n > sizeof state) {
            (void)MsgError(rcvid, EMSGSIZE);
        } else {
            (void)MsgReply(rcvid, (long)n, state, n);
        }
        break;
    case TMR_CTL_SET_STATE: {
        ssize_t got;
        int rc;

        if (hdr.len > sizeof state) {
            (void)MsgError(rcvid, EMSGSIZE);
            break;
        }
        /* The service's own buffer may hold only the start of the message; read the state from the sender. */
        got = MsgRead(rcvid, state, hdr.len, sizeof hdr);
        if (got < 0 || (size_t)got != hdr.len) {
            (void)MsgError(rcvid, EBADMSG);
            break;
        }
        rc = ops->set_state(ops->ctx, state, hdr.len);
        if (rc == 0) {
            (void)MsgReply(rcvid, 0, NULL, 0);
        } else {
            (void)MsgError(rcvid, rc);
        }
        break;
    }
    case TMR_CTL_DIGEST:
        n = ops->get_state(ops->ctx, state, sizeof state);
        if (n > sizeof state) {
            (void)MsgError(rcvid, EMSGSIZE);
        } else {
            uint64_t digest = tmr_digest64(state, n);

            (void)MsgReply(rcvid, 0, &digest, sizeof digest);
        }
        break;
    case TMR_CTL_KEEP:
        keep = true; /* from the parent: nobody else's control message other than a read comes this far */
        (void)MsgReply(rcvid, 0, NULL, 0);
        break;
    default:
        (void)MsgError(rcvid, ENOSYS);
        break;
    }
    return 1;
}
