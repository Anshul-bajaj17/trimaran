/*
 * tmr_drop_root(): give up root and keep only the abilities of the role. include/tmr/privilege.h says what
 * and why.
 */
#include "tmr/privilege.h"

#include <errno.h>
#include <grp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/procmgr.h>
#include <secpol/secpol.h>

enum { KEEP_NO = 0, KEEP_SELF = 1, KEEP_AND_PASS_ON = 2 };

static const struct {
    unsigned id;
    const char *name;
    int proxy;
    int service;
} kept[] = {
    { PROCMGR_AID_PATHSPACE, "pathspace", KEEP_SELF, KEEP_NO },
    { PROCMGR_AID_PUBLIC_CHANNEL, "public_channel", KEEP_AND_PASS_ON, KEEP_AND_PASS_ON },
    { PROCMGR_AID_SPAWN, "spawn", KEEP_SELF, KEEP_NO },
    { PROCMGR_AID_PROT_EXEC, "prot_exec", KEEP_SELF, KEEP_NO },
    { PROCMGR_AID_MAP_FIXED, "map_fixed", KEEP_SELF, KEEP_NO },
};
#define KEPT (sizeof kept / sizeof kept[0])

static int has_type; /* this process has a type of a security policy; set by take_type() */

const char *tmr_role_abilities(tmr_role_t role)
{
    if (role == TMR_ROLE_PROXY) {
        return has_type ? "pathspace public_channel spawn, and the policy's settypeid and channel_connect"
                        : "pathspace public_channel spawn prot_exec map_fixed";
    }
    return role == TMR_ROLE_SERVICE ? "public_channel" : "none";
}

int tmr_parse_user(const char *text, uid_t *uid, gid_t *gid)
{
    char *end;
    unsigned long u, g;

    if (text == NULL || *text < '0' || *text > '9') {
        return -1;
    }
    errno = 0;
    u = strtoul(text, &end, 10);
    g = u;
    if (*end == ':') {
        if (end[1] < '0' || end[1] > '9') {
            return -1;
        }
        g = strtoul(end + 1, &end, 10);
    }
    if (*end != '\0' || errno != 0 || u == 0 || g == 0 || u > 0x7fffffffUL || g > 0x7fffffffUL) {
        return -1;
    }
    *uid = (uid_t)u;
    *gid = (gid_t)g;
    return 0;
}

static int fail(char *why, size_t why_size, int err, const char *what)
{
    if (err == 0) {
        err = EPERM;
    }
    snprintf(why, why_size, "%s: %s", what, strerror(err));
    return err;
}

/*
 * The QNX security policy, when one is in force (image/tmr.secpol; PLAN.md 6.14; test S28).
 *
 * The proxy takes the policy's type for it, tmr_proxy_t, by the name "tmr_proxy", unless whoever started
 * it gave it a type already (on -T). From then on the image's policy says what the process may hold and
 * where it may attach, gives what it spawns the replicas' type, and lets only the proxy's type connect to a
 * replica's channel. If the policy knows the name and the type cannot be taken (the process is not root
 * and was given no type), that is an error and the proxy must not serve: its replicas would have no type
 * and the policy would protect none of them.
 *
 * *typed says whether this process has a type, its own or one it was spawned with. Such a process does
 * not allow itself any ability (it takes what the policy gives); it denies and locks.
 *
 * With no policy, or with one that does not know the proxy, nothing is done here and nothing is lost:
 * what follows in tmr_drop_root() is all there was before.
 */
static int take_type(tmr_role_t role, int *typed)
{
    uint32_t policy = 0;

    *typed = 0;
    if (secpol_get_policy_id(&policy) != 0 || policy == SECPOL_POLICY_ID_NO_POLICY) {
        return 0;
    }
    if (secpol_type_id() == 0 && role == TMR_ROLE_PROXY
        && secpol_resolve_name(NULL, "tmr_proxy", 0) != SECPOL_INVALID_TYPE) {
        if (secpol_transition_type(NULL, "tmr_proxy", 0) != 0) {
            return errno != 0 ? errno : EPERM;
        }
    }
    *typed = secpol_type_id() != 0;
    has_type = *typed;
    return 0;
}

int tmr_policy_typed(void)
{
    return has_type;
}

int tmr_drop_root(tmr_role_t role, uid_t uid, gid_t gid, char *why, size_t why_size)
{
    const char *without = getenv("TMR_TEST_WITHOUT");
    int keep[PROCMGR_AID_MAX + 1];
    int root = geteuid() == 0;
    int typed;
    char what[64];
    int rc;

    if (root && (uid == 0 || gid == 0)) {
        return fail(why, why_size, EINVAL, "the user and the group to run as must not be root (0)");
    }
    rc = take_type(role, &typed);
    if (rc != 0) {
        return fail(why, why_size, rc, "the security policy's type for the proxy (tmr_proxy_t) could not be taken");
    }
    memset(keep, 0, sizeof keep);
    for (size_t i = 0; i < KEPT; i++) {
        keep[kept[i].id] = role == TMR_ROLE_PROXY ? kept[i].proxy : role == TMR_ROLE_SERVICE ? kept[i].service : KEEP_NO;
        if (without != NULL && strcmp(without, kept[i].name) == 0) {
            keep[kept[i].id] = KEEP_NO;
        }
        if (typed && (kept[i].id == PROCMGR_AID_PROT_EXEC || kept[i].id == PROCMGR_AID_MAP_FIXED)) {
            /* Not kept by a process with a type: our policy gives the replicas' type what a replica is to
             * have (image/tmr.secpol; S27 part 5). */
            keep[kept[i].id] = KEEP_NO;
        }
    }

    /*
     * Each ability in a call of its own, so that nothing depends on what a list does with the abilities it
     * does not name. An ability that is not kept is denied and locked for root and for every other user,
     * in this process. What a process it spawns is left with is not set here: a replica that makes this
     * call itself gives up the rest (README, "What a replica is left with"; S28 part 3). One that is kept is allowed (by root without a
     * type; otherwise left as it was given) and locked. Root keeps SETUID and SETGID for the moment: this
     * code uses them to take the user, and denies them below.
     */
    for (unsigned id = 0; id <= PROCMGR_AID_MAX; id++) {
        unsigned pass_on = keep[id] == KEEP_SELF ? PROCMGR_AOP_INHERIT_NO : PROCMGR_AOP_INHERIT_YES;

        if (typed && role == TMR_ROLE_PROXY && (id == PROCMGR_AID_SETTYPEID || id == PROCMGR_AID_CHANNEL_CONNECT)) {
            /* The policy's, left here as the policy gives them, each for the replicas' type alone: the type a
             * replica is started with, and the one channel type the policy lets the proxy connect to. */
            continue;
        }
        if (root && (id == PROCMGR_AID_SETUID || id == PROCMGR_AID_SETGID)) {
            /* Not locked yet: this code uses them to take the user. They are denied and locked below. */
            rc = procmgr_ability(0, PROCMGR_ADN_NONROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_INHERIT_YES | id, PROCMGR_AID_EOL);
        } else if (keep[id] == KEEP_NO) {
            rc = procmgr_ability(0, PROCMGR_ADN_NONROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK | pass_on | id,
                                 PROCMGR_ADN_ROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK | pass_on | id, PROCMGR_AID_EOL);
        } else {
            rc = procmgr_ability(0, PROCMGR_ADN_NONROOT | (root && !typed ? PROCMGR_AOP_ALLOW : 0u) | PROCMGR_AOP_LOCK | pass_on | id,
                                 PROCMGR_ADN_ROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK | pass_on | id, PROCMGR_AID_EOL);
        }
        if (rc != EOK) {
            snprintf(what, sizeof what, "procmgr_ability() for ability %u", id);
            return fail(why, why_size, rc, what);
        }
    }

    if (root) {
        /* For good: the real, the effective and the saved ids, and no group but this one. */
        if (setgroups(1, &gid) == -1) {
            return fail(why, why_size, errno, "setgroups()");
        }
        if (setgid(gid) == -1) {
            return fail(why, why_size, errno, "setgid()");
        }
        if (setuid(uid) == -1) {
            return fail(why, why_size, errno, "setuid()");
        }
        if (getuid() != uid || geteuid() != uid || getgid() != gid || getegid() != gid) {
            return fail(why, why_size, EPERM, "the user or the group is not the one that was asked for");
        }
    }
    if (geteuid() == 0 || getuid() == 0) {
        return fail(why, why_size, EPERM, "still root");
    }

    /* Now root's two as well, and whatever a system has added to the table; not meant to change one locked above. */
    rc = procmgr_ability(0,
                         PROCMGR_ADN_ROOT | PROCMGR_ADN_NONROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK | PROCMGR_AOP_INHERIT_YES
                             | PROCMGR_AID_SETUID,
                         PROCMGR_ADN_ROOT | PROCMGR_ADN_NONROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK | PROCMGR_AOP_INHERIT_YES
                             | PROCMGR_AID_SETGID,
                         PROCMGR_AID_EOL);
    if (rc == EOK) {
        rc = procmgr_ability(0, PROCMGR_ADN_ROOT | PROCMGR_ADN_NONROOT | PROCMGR_AOP_DENY | PROCMGR_AOP_LOCK
                                    | PROCMGR_AOP_INHERIT_YES | PROCMGR_AID_EOL);
    }
    if (rc != EOK) {
        return fail(why, why_size, rc, "procmgr_ability() for the abilities that are left");
    }
    if (setuid(0) == 0 || seteuid(0) == 0) {
        return fail(why, why_size, EPERM, "root could be taken back");
    }
    return 0;
}

int tmr_service_not_root(const char *program)
{
    char why[160];

    if (tmr_drop_root(TMR_ROLE_SERVICE, TMR_DEFAULT_UID, TMR_DEFAULT_GID, why, sizeof why) != 0) {
        fprintf(stderr, "%s: cannot give up root and the abilities a service does not need: %s\n", program, why);
        return -1;
    }
    return 0;
}

int tmr_client_not_root(const char *program)
{
    char why[160];

    if (tmr_drop_root(TMR_ROLE_CLIENT, TMR_CLIENT_UID, TMR_CLIENT_GID, why, sizeof why) != 0) {
        fprintf(stderr, "%s: cannot give up root and the abilities a client does not need: %s\n", program, why);
        return -1;
    }
    return 0;
}
