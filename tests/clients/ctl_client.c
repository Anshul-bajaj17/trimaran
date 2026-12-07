/*
 * ctl_client <name> ping
 * ctl_client <name> get
 * ctl_client <name> set <hex bytes>
 * ctl_client <name> digest
 * ctl_client <name> raw <op> <len> <reserved> [<hex bytes>]
 * ctl_client <name> copy <other name>
 * ctl_client -r <name> <program> [<argument>...]
 *
 * Test client for the state contract (PLAN.md 2.9, include/tmr/protocol.h).
 * It sends one control message, of the kind tmr_proxy sends to a replica,
 * to whatever is registered as <name>, and prints what came back. Test S17
 * points it at a single counter_svc to check libtmr_replica without a
 * proxy; other tests point it at a proxy, which must refuse it: control
 * messages are the proxy's own and are not for clients.
 *
 *   ping    prints  ping: status=0 magic=ok version=<v> state_max=<bytes>
 *   get     prints  get: status=<length> bytes=<hex> digest=<hex>
 *           the digest is worked out here, from the bytes that arrived
 *   set     sends the given bytes as the new state; prints  set: status=0
 *   digest  prints  digest: status=0 digest=<hex>, worked out by the service
 *   raw     sends a header with the given op, len and reserved fields, and
 *           the given bytes after it, whether or not that makes sense;
 *           prints  raw: status=<s>
 *   copy    does by hand what the proxy's resync does: takes the state of
 *           <name>, gives it to <other name>, takes that one's state and
 *           compares. Prints  copy: bytes=<n> digest=<hex> set=<status>
 *           verify=same, or verify=different
 * A message that is answered with an error prints  <case>: error=<NAME>.
 * Exit status 0 unless it could not run: the judgement is the script's.
 *
 * -r  relay: starts <program> with its arguments as a child of this
 *     process, waits until the child has registered <name>, registers
 *     <name>.via and passes every message sent to <name>.via on to the
 *     child, as it is, and the child's answer back. The relay is then the
 *     child's parent, the one process libtmr_replica answers control
 *     messages from (include/tmr/replica.h). S17 uses it to test the
 *     library on a single service without a proxy: ctl_client <name>.via
 *     ping reaches the service as a PING from its parent. It runs until it
 *     is killed.
 */
#include <errno.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <spawn.h>
#include <time.h>
#include <sys/iomsg.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "digest.h"
#include "tmr/protocol.h"

#define OPEN_WAIT_MS 5000u
#define SHOWN_MAX    32u /* bytes of a state printed in full */

static uint8_t payload[TMR_STATE_MAX + 4096u];
static uint8_t reply[TMR_STATE_MAX + 4096u];

extern char **environ;

static const char *error_name(int err)
{
    static char other[24];

    switch (err) {
    case EPERM:
        return "EPERM";
    case EINVAL:
        return "EINVAL";
    case ENOSYS:
        return "ENOSYS";
    case EMSGSIZE:
        return "EMSGSIZE";
    case EBADMSG:
        return "EBADMSG";
    case EIO:
        return "EIO";
    case ESRCH:
        return "ESRCH";
    default:
        snprintf(other, sizeof other, "errno_%d", err);
        return other;
    }
}

/* Turns "0a1b..." into bytes. Returns the number of bytes, or -1. */
static long parse_hex(const char *hex, uint8_t *out, size_t cap)
{
    size_t n = strlen(hex);

    if (n % 2 != 0 || n / 2 > cap) {
        return -1;
    }
    for (size_t i = 0; i < n / 2; i++) {
        unsigned byte;

        if (sscanf(hex + 2 * i, "%2x", &byte) != 1) {
            return -1;
        }
        out[i] = (uint8_t)byte;
    }
    return (long)(n / 2);
}

static void print_hex(const uint8_t *p, size_t n)
{
    for (size_t i = 0; i < n && i < SHOWN_MAX; i++) {
        printf("%02x", p[i]);
    }
    if (n > SHOWN_MAX) {
        printf("...");
    }
}

static int open_service(const char *name)
{
    for (unsigned waited = 0; waited < OPEN_WAIT_MS; waited += 10) {
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 10000000L };
        int coid = name_open(name, 0);

        if (coid != -1 || errno != ENOENT) {
            return coid;
        }
        (void)nanosleep(&ts, NULL);
    }
    errno = ENOENT;
    return -1;
}

static int bad_magic; /* send the control header with a wrong magic: a service request that shares only the type */

/* Sends one control message. Returns what MsgSendv() returned; if that is -1, the caller reports errno as the service's error. */
static long send_ctl(int coid, unsigned op, uint32_t len, uint32_t reserved, size_t payload_len)
{
    struct tmr_ctl_hdr hdr = { (uint16_t)TMR_CTL_TYPE, (uint16_t)op, TMR_CTL_MAGIC, len, reserved };
    iov_t siov[2];
    iov_t riov[1];

    if (bad_magic) {
        hdr.magic = (__typeof__(hdr.magic))~hdr.magic;
    }
    SETIOV(&siov[0], &hdr, sizeof hdr);
    SETIOV(&siov[1], payload, payload_len);
    SETIOV(&riov[0], reply, sizeof reply);
    memset(reply, 0, sizeof reply);
    return MsgSendv(coid, siov, payload_len > 0 ? 2 : 1, riov, 1);
}

/* -r: the parent of one service, passing on whatever is sent to <name>.via. */
static int relay(char **argv)
{
    const char *name = argv[0];
    char via[256];
    name_attach_t *att;
    pid_t child;
    int rc;
    int coid;

    (void)snprintf(via, sizeof via, "%s.via", name);
    rc = posix_spawn(&child, argv[1], NULL, NULL, &argv[1], environ);
    if (rc != 0) {
        printf("ctl_client: relay: posix_spawn(%s): %s\n", argv[1], strerror(rc));
        return 1;
    }
    coid = open_service(name);
    if (coid == -1) {
        printf("ctl_client: relay: name_open(%s): %s\n", name, strerror(errno));
        return 1;
    }
    att = name_attach(NULL, via, 0);
    if (att == NULL) {
        printf("ctl_client: relay: name_attach(%s): %s\n", via, strerror(errno));
        return 1;
    }
    printf("ctl_client: relay: %s is pid %d, reached through %s\n", name, (int)child, via);
    for (;;) {
        struct _msg_info info;
        uint16_t type = 0;
        size_t rlen;
        long status;
        rcvid_t rcvid = MsgReceive(att->chid, payload, sizeof payload, &info);

        if (rcvid == -1) {
            if (errno == EINTR) {
                continue;
            }
            printf("ctl_client: relay: MsgReceive: %s\n", strerror(errno));
            return 1;
        }
        if (rcvid == 0) {
            struct _pulse pulse;

            memcpy(&pulse, payload, sizeof pulse);
            if (pulse.code == _PULSE_CODE_DISCONNECT) {
                (void)ConnectDetach(pulse.scoid);
            }
            continue;
        }
        if (info.msglen >= (long)sizeof type) {
            memcpy(&type, payload, sizeof type);
        }
        if (info.msglen < (long)sizeof type || type <= _IO_MAX) {
            (void)MsgError(rcvid, ENOSYS);
            continue;
        }
        if (info.srcmsglen < 0 || info.srcmsglen > (long)sizeof payload || info.dstmsglen < 0) {
            (void)MsgError(rcvid, EMSGSIZE);
            continue;
        }
        rlen = (size_t)info.dstmsglen < sizeof reply ? (size_t)info.dstmsglen : sizeof reply;
        memset(reply, 0, rlen);
        status = MsgSend(coid, payload, (size_t)info.srcmsglen, reply, rlen);
        if (status == -1) {
            (void)MsgError(rcvid, errno);
        } else {
            (void)MsgReply(rcvid, status, reply, rlen);
        }
    }
}

int main(int argc, char **argv)
{
    const char *what;
    long status;
    long n = 0;
    int coid;

    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc >= 4 && strcmp(argv[1], "-r") == 0) {
        return relay(&argv[2]);
    }
    if (argc < 3) {
        fprintf(stderr, "usage: ctl_client <name> ping | get | digest | set <hex> | copy <other name> |\n"
                        "                         raw <op> <len> <reserved> [<hex>]\n"
                        "       ctl_client -r <name> <program> [<argument>...]\n");
        return 2;
    }
    what = argv[2];
    coid = open_service(argv[1]);
    if (coid == -1) {
        printf("ctl_client: name_open(%s): %s\n", argv[1], strerror(errno));
        return 1;
    }

    if (strcmp(what, "ping") == 0 && argc == 3) {
        status = send_ctl(coid, TMR_CTL_PING, 0, 0, 0);
        if (status != -1) {
            struct tmr_ctl_pong pong;

            memcpy(&pong, reply, sizeof pong);
            printf("ctl_client: ping: status=%ld magic=%s version=%u state_max=%u\n", status,
                   pong.magic == TMR_CTL_MAGIC ? "ok" : "wrong", (unsigned)pong.version, (unsigned)pong.state_max);
            return 0;
        }
    } else if (strcmp(what, "get") == 0 && argc == 3) {
        status = send_ctl(coid, TMR_CTL_GET_STATE, 0, 0, 0);
        if (status != -1) {
            size_t len = status >= 0 && (size_t)status <= sizeof reply ? (size_t)status : 0;

            printf("ctl_client: get: status=%ld bytes=", status);
            print_hex(reply, len);
            printf(" digest=%016" PRIx64 "\n", tmr_digest64(reply, len));
            return 0;
        }
    } else if (strcmp(what, "badmagic") == 0 && argc == 3) {
        bad_magic = 1;
        status = send_ctl(coid, TMR_CTL_PING, 0, 0, 0);
        if (status != -1) {
            printf("ctl_client: badmagic: status=%ld\n", status);
            return 0;
        }
    } else if (strcmp(what, "digest") == 0 && argc == 3) {
        status = send_ctl(coid, TMR_CTL_DIGEST, 0, 0, 0);
        if (status != -1) {
            uint64_t digest;

            memcpy(&digest, reply, sizeof digest);
            printf("ctl_client: digest: status=%ld digest=%016" PRIx64 "\n", status, digest);
            return 0;
        }
    } else if (strcmp(what, "set") == 0 && argc == 4 && (n = parse_hex(argv[3], payload, sizeof payload)) >= 0) {
        status = send_ctl(coid, TMR_CTL_SET_STATE, (uint32_t)n, 0, (size_t)n);
        if (status != -1) {
            printf("ctl_client: set: status=%ld\n", status);
            return 0;
        }
    } else if (strcmp(what, "raw") == 0 && (argc == 6 || argc == 7)
               && (argc == 6 || (n = parse_hex(argv[6], payload, sizeof payload)) >= 0)) {
        status = send_ctl(coid, (unsigned)strtoul(argv[3], NULL, 0), (uint32_t)strtoul(argv[4], NULL, 0),
                          (uint32_t)strtoul(argv[5], NULL, 0), (size_t)n);
        if (status != -1) {
            printf("ctl_client: raw: status=%ld\n", status);
            return 0;
        }
    } else if (strcmp(what, "copy") == 0 && argc == 4) {
        int to = open_service(argv[3]);
        size_t len;

        if (to == -1) {
            printf("ctl_client: name_open(%s): %s\n", argv[3], strerror(errno));
            return 1;
        }
        status = send_ctl(coid, TMR_CTL_GET_STATE, 0, 0, 0);
        if (status >= 0 && (size_t)status <= TMR_STATE_MAX) {
            long set;

            len = (size_t)status;
            memcpy(payload, reply, len);
            set = send_ctl(to, TMR_CTL_SET_STATE, (uint32_t)len, 0, len);
            if (set == -1) {
                printf("ctl_client: copy: bytes=%zu set_error=%s\n", len, error_name(errno));
                return 0;
            }
            status = send_ctl(to, TMR_CTL_GET_STATE, 0, 0, 0);
            if (status != -1) {
                printf("ctl_client: copy: bytes=%zu digest=%016" PRIx64 " set=%ld verify=%s\n", len,
                       tmr_digest64(payload, len), set,
                       (size_t)status == len && memcmp(payload, reply, len) == 0 ? "same" : "different");
                return 0;
            }
        }
    } else {
        fprintf(stderr, "ctl_client: bad arguments\n");
        return 2;
    }
    printf("ctl_client: %s: error=%s\n", what, error_name(errno));
    return 0;
}
