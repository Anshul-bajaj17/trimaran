/*
 * Stage 0 acceptance test.
 *
 * Proves two things: the toolchain builds for QNX 8.0, and the binary runs on
 * the QEMU target. It sends itself one pulse over a private channel and passes
 * when it reads back the code and value it sent.
 *
 * Exit status: 0 on PASS, non-zero on FAIL.
 */
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/utsname.h>
#include <unistd.h>

#define HELLO_PULSE_CODE  (_PULSE_CODE_MINAVAIL + 1)
#define HELLO_PULSE_VALUE 42

int main(void)
{
    struct utsname u;
    struct _pulse pulse;
    int chid;
    int coid;

    if (uname(&u) != 0) {
        printf("STAGE0 FAIL: uname: %s\n", strerror(errno));
        return 1;
    }
    printf("hello from %s %s %s on %s, node %s, pid %d\n",
           u.sysname, u.release, u.version, u.machine, u.nodename, (int)getpid());
    printf("compiled with __QNX__=%d _NTO_VERSION=%d\n", __QNX__, _NTO_VERSION);

    chid = ChannelCreate(_NTO_CHF_PRIVATE);
    if (chid == -1) {
        printf("STAGE0 FAIL: ChannelCreate: %s\n", strerror(errno));
        return 1;
    }
    coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
    if (coid == -1) {
        printf("STAGE0 FAIL: ConnectAttach: %s\n", strerror(errno));
        return 1;
    }
    if (MsgSendPulse(coid, -1, HELLO_PULSE_CODE, HELLO_PULSE_VALUE) == -1) {
        printf("STAGE0 FAIL: MsgSendPulse: %s\n", strerror(errno));
        return 1;
    }
    if (MsgReceivePulse(chid, &pulse, sizeof pulse, NULL) == -1) {
        printf("STAGE0 FAIL: MsgReceivePulse: %s\n", strerror(errno));
        return 1;
    }
    if (pulse.code != HELLO_PULSE_CODE || pulse.value.sival_int != HELLO_PULSE_VALUE) {
        printf("STAGE0 FAIL: pulse code %d value %d\n", (int)pulse.code, pulse.value.sival_int);
        return 1;
    }
    printf("native pulse round trip: code %d value %d\n", (int)pulse.code, pulse.value.sival_int);

    (void)ConnectDetach(coid);
    (void)ChannelDestroy(chid);

    printf("STAGE0 PASS\n");
    return 0;
}
