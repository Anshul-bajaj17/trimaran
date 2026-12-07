/*
 * policy_probe: what test S28 needs to look at a QNX security policy from the inside (PLAN.md 6.14).
 *
 *   policy_probe id                  prints whether a security policy is in force and this process's type id
 *   policy_probe nopen <name>        opens the name and sends one message; says which call failed, if one did
 *   policy_probe attach <path>       resmgr_attach() of the path; says whether it was allowed
 *   policy_probe spawn <program...>  posix_spawn() of the program; waits for it
 *   policy_probe serve [...] <name>  a service that does NOT link libtmr_replica: attaches the name (its last
 *                                    argument, as tmr_proxy gives it) and answers every message from
 *                                    whoever sends it with the number 42. It gives up nothing: it stands for
 *                                    a service that knows nothing of the proxy.
 *
 * Every result is one line that starts with "policy_probe: ".
 */
#include <errno.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/iofunc.h>
#include <sys/iomsg.h>
#include <sys/neutrino.h>
#include <sys/wait.h>
#include <secpol/secpol.h>

extern char **environ;

static int cmd_id(void)
{
    uint32_t policy = 0;
    int rc = secpol_get_policy_id(&policy);

    printf("policy_probe: policy=%s type=%u uid=%d\n", rc == 0 && policy != SECPOL_POLICY_ID_NO_POLICY ? "yes" : "no",
           (unsigned)secpol_type_id(), (int)geteuid());
    return 0;
}

static int cmd_nopen(const char *name)
{
    char msg[8] = "probe";
    int32_t answer = 0;
    int coid = name_open(name, 0);

    if (coid == -1) {
        printf("policy_probe: %s: refused at the connection: %s\n", name, strerror(errno));
        return 1;
    }
    if (MsgSend(coid, msg, sizeof msg, &answer, sizeof answer) == -1) {
        printf("policy_probe: %s: connected; the message was refused: %s\n", name, strerror(errno));
        return 1;
    }
    printf("policy_probe: %s: connected; answer=%d\n", name, (int)answer);
    return 0;
}

static int cmd_attach(const char *path)
{
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    static iofunc_attr_t attr;
    dispatch_t *dpp = dispatch_create();

    if (dpp == NULL) {
        printf("policy_probe: %s: dispatch_create(): %s\n", path, strerror(errno));
        return 2;
    }
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    iofunc_attr_init(&attr, S_IFNAM | 0444, NULL, NULL);
    if (resmgr_attach(dpp, NULL, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        printf("policy_probe: %s: not attached: %s\n", path, strerror(errno));
        return 1;
    }
    printf("policy_probe: %s: attached\n", path);
    return 0;
}

static int cmd_spawn(char **argv)
{
    pid_t pid;
    int status = 0;
    int rc = posix_spawn(&pid, argv[0], NULL, NULL, argv, environ);

    if (rc != 0) {
        printf("policy_probe: spawn %s: refused: %s\n", argv[0], strerror(rc));
        return 1;
    }
    (void)waitpid(pid, &status, 0);
    printf("policy_probe: spawn %s: started; it ended with status %d\n", argv[0], WEXITSTATUS(status));
    return 0;
}

static int cmd_serve(const char *name)
{
    name_attach_t *att = name_attach(NULL, name, 0);

    if (att == NULL) {
        printf("policy_probe: serve %s: name_attach(): %s\n", name, strerror(errno));
        return 1;
    }
    for (;;) {
        union {
            struct _pulse pulse;
            uint16_t type;
            char bytes[256];
        } msg;
        rcvid_t rcvid = MsgReceive(att->chid, &msg, sizeof msg, NULL);

        if (rcvid == -1) {
            return 1;
        }
        if (rcvid == 0) {
            if (msg.pulse.code == _PULSE_CODE_DISCONNECT) {
                (void)ConnectDetach(msg.pulse.scoid);
            }
            continue;
        }
        if (msg.type == _IO_CONNECT) {
            (void)MsgReply(rcvid, EOK, NULL, 0);
        } else {
            int32_t answer = 42;

            (void)MsgReply(rcvid, EOK, &answer, sizeof answer);
        }
    }
}

int main(int argc, char **argv)
{
    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc == 2 && strcmp(argv[1], "id") == 0) {
        return cmd_id();
    }
    if (argc == 3 && strcmp(argv[1], "nopen") == 0) {
        return cmd_nopen(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "attach") == 0) {
        return cmd_attach(argv[2]);
    }
    if (argc >= 3 && strcmp(argv[1], "spawn") == 0) {
        return cmd_spawn(&argv[2]);
    }
    if (argc >= 3 && strcmp(argv[1], "serve") == 0) {
        return cmd_serve(argv[argc - 1]);
    }
    fprintf(stderr, "usage: policy_probe id | nopen <name> | attach <path> | spawn <program...> | serve [...] <name>\n");
    return 2;
}
