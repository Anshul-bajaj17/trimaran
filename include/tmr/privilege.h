/*
 * Not root: tmr_proxy, its replicas and the services give up root when they start, and keep only the
 * abilities they need. Test S27.
 *
 * tmr_drop_root() sets the process's user and its abilities (procmgr_ability()). It is called first thing
 * in main():
 *
 *   started as root        every ability is denied and locked, for root and for every other user, except
 *                          those of the role; then the process takes the given user and group for good
 *                          (real, effective and saved ids, no other group); SETUID and SETGID are then denied and locked.
 *   started as another     the user is the launcher's choice and is kept. Every ability but those of the
 *   user                   role is denied and locked; those of the role are locked as the launcher gave
 *                          them. What the launcher did not give, the process does not ask for.
 *
 * The abilities, and what each is for:
 *
 *   TMR_ROLE_PROXY    PATHSPACE       resmgr_attach() of /dev/tmr/<group>/status and ctl
 *                     PUBLIC_CHANNEL  the channel clients connect to, and its name (name_attach())
 *                     SPAWN           posix_spawn() of the replicas
 *                     PROT_EXEC,      kept for posix_spawn() of the replicas as well
 *                     MAP_FIXED
 *   TMR_ROLE_SERVICE  PUBLIC_CHANNEL  the channel the proxy, or a client, connects to, and its name
 *   TMR_ROLE_CLIENT   none            lander_sim and pump_sim keep no ability
 *
 * Nothing else: no PRIORITY (and the proxy refuses -P and -b above 63), no SETUID, no SIGNAL, no reading of other processes.
 * Of the proxy's five, only PUBLIC_CHANNEL is marked to be inherited by what it spawns. A service that calls
 * tmr_drop_root() itself keeps PUBLIC_CHANNEL alone.
 *
 * With a QNX security policy in force that names the proxy (image/tmr.secpol; PLAN.md 6.14; test S28),
 * the proxy first takes the policy's type tmr_proxy_t, and what it spawns is given tmr_replica_t by the
 * policy. All of the above is then done as well: the abilities image/tmr.secpol leaves to a type beyond
 * what the role needs are unlocked there, and tmr_drop_root() denies and locks them. Two abilities the proxy then holds beside its own are the policy's, each for the
 * replicas' type alone: SETTYPEID (the type of what it spawns) and CHANNEL_CONNECT (the one typed channel
 * it may connect to). If the policy names the proxy and the type cannot be taken, that is an error.
 *
 * It fails closed: if an ability cannot be set or the user cannot be taken, it returns an error and the
 * caller must end. TMR_TEST_WITHOUT=<name> in the environment leaves one ability of the role out (pathspace,
 * public_channel, spawn, prot_exec, map_fixed); it can only take away. For S27.
 */
#ifndef TMR_PRIVILEGE_H
#define TMR_PRIVILEGE_H

#include <stddef.h>
#include <sys/types.h>

/* The user and group a program takes when it is started as root and is told no other. No account is needed. */
#define TMR_DEFAULT_UID 990
#define TMR_DEFAULT_GID 990

/* The user of the demos' clients, lander_sim and pump_sim: not root, and not the services' user either, so that
 * a client shares no user with the proxy or a replica. */
#define TMR_CLIENT_UID 991
#define TMR_CLIENT_GID 991

/* The highest -P and -b tmr_proxy accepts (main.c); it keeps no PRIORITY ability. */
#define TMR_MAX_PRIO 63

typedef enum { TMR_ROLE_PROXY, TMR_ROLE_SERVICE, TMR_ROLE_CLIENT } tmr_role_t;

/*
 * Returns 0, or an errno value with one line in why[] that names what failed. uid and gid are used only
 * when the process is root; neither may be 0.
 */
int tmr_drop_root(tmr_role_t role, uid_t uid, gid_t gid, char *why, size_t why_size);

/* After tmr_drop_root(): 1 if this process has a type of a security policy, 0 if not (no policy is in force,
 * or one that does not name the proxy). */
int tmr_policy_typed(void);

/* For a service's main(): tmr_drop_root(TMR_ROLE_SERVICE) with the default user. Prints why and returns -1 on error. */
int tmr_service_not_root(const char *program);

/* For a client's main(): tmr_drop_root(TMR_ROLE_CLIENT) with the clients' user. Prints why and returns -1 on error. */
int tmr_client_not_root(const char *program);

/* "<uid>" or "<uid>:<gid>", decimal, neither 0. Without a gid the group is the uid's number. Returns 0 or -1. */
int tmr_parse_user(const char *text, uid_t *uid, gid_t *gid);

/* The names of the role's abilities, for a log line. */
const char *tmr_role_abilities(tmr_role_t role);

#endif
