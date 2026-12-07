/*
 * tmr_proxy [options] <service-name> <program> [args...]
 *
 * Runs three replicas of a QNX message-passing service and stands in front
 * of them under <service-name>. Every client request is sent to all three,
 * the replies are voted on, and the client gets an answer only when two
 * replicas produced it identically. Design: PLAN.md section 2.
 *
 * Each replica is started as "<program> [args...] <replica-name>", where
 * <replica-name> is <service-name>.r<slot>.g<generation>. The service must
 * register that name with name_attach().
 *
 * Options:
 *   -d <ms>    request deadline: a replica that has not answered by then is
 *              faulty and is killed (default 100)
 *   -r <how>   what becomes of a replica that was taken out:
 *                resync     it is started again and given the state of the
 *                           two others before it votes again (default). The
 *                           service must give and take its state: it links
 *                           libtmr_replica (include/tmr/replica.h). The
 *                           proxy finds out with a PING while the group
 *                           forms; if the service does not answer it, the
 *                           proxy says so and behaves as with "off"
 *                stateless  it is started again and rejoins as soon as it is
 *                           connected. Only for a service that keeps nothing
 *                           from one request to the next: a fresh replica of
 *                           any other service would answer differently
 *                off        it stays down and the group goes on with two
 *   -R <ms>    resync deadline: a state copy that is not finished that long
 *              after the two healthy replicas were asked for their state
 *              is given up, and a replica that owes an answer at that
 *              moment is faulty. The wait before it, for the requests that
 *              were open, is not counted: it ends by -d (default 1000)
 *   -n <count> restart budget: starts of one slot in a row without the
 *              replica giving one right answer, after which the slot is
 *              left FAILED (default 5)
 *   -t <ms>    start deadline: a replica that is not connected that long
 *              after its start was ordered is killed (default 2000)
 *   -P <prio>  supervisor priority, used for the deadline and process-death
 *              pulses; clients are expected to run below it (default 50)
 *   -b <prio>  base priority of the replicas (default 5)
 *   -s <n>     state scrub: every n requests the proxy closes intake, lets
 *              the open requests finish, and compares a digest of the state
 *              of each of its three replicas; one that differs from two
 *              that agree is taken out and replaced, before its state has
 *              shown in an answer. Needs -r resync and a service that links
 *              libtmr_replica. 0, the default: no scrub
 *   -k <file>  keep the group across a restart of the proxy (PLAN.md 13.13,
 *              src/proxy/keep.c). The proxy writes to <file>, the record,
 *              what the group is. A proxy that is started with the same
 *              record after this one was killed does not adopt the replicas
 *              it finds: it asks each for its state, takes the state two of
 *              them agree on, gives it to three new replicas, checks what
 *              they hold, and then stops the old ones. If fewer than two
 *              agree it begins in SAFE_STOP, and stays there until "reset".
 *              Needs -r resync, a start as root, the security policy, and a
 *              record that is root's in a directory that is root's; the
 *              proxy says which of these is missing and does not start. A
 *              second proxy for the same service ends with status 3. With
 *              -k one request is open at a time. Off by default
 *
 * This is the stage 6 version (PLAN.md section 6): forward and vote, with a
 * replica taken out when its answer differs, when it misses the deadline,
 * when it dies or when the scrub finds its state to differ; restart with a
 * budget; state resync for a service that keeps state, and rejoin at once
 * for one that is declared stateless.
 *
 * The proxy ends itself, with "fatal: no request has been taken for ..." in
 * its log and exit status 1, if it has gone longer without taking a request
 * than -d and -R allow (voter.c, intake_guard).
 *
 * While it runs, "cat /dev/tmr/<service-name>/status" shows the group, and
 * "slog2info -b tmr_proxy" the event log.
 * Signals: SIGUSR1 prints the statistics; SIGTERM and SIGINT print them,
 * stop the replicas and exit.
 */
#include "proxy.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/wait.h>

proxy_t g;

static name_attach_t *attached;

static atomic_bool stopping; /* tmr_shutdown() has been called */

bool tmr_stopping(void)
{
    return atomic_load(&stopping);
}

/*
 * Ends the proxy: the name goes, every replica is killed and collected, and
 * the process exits. Called by the voter on SIGTERM or SIGINT, and by any
 * thread through tmr_fatal().
 *
 * Only the first caller does the work. A worker may be in MsgSend() to a
 * replica at this moment; our code allows for it to come back from that once
 * the replica is killed, while this is going on, and for its pulse to the
 * voter to fail then. It must not start a second shutdown beside this one (worker.c, pulse_voter), and no thread that gets
 * here after the first may go on: it waits behind the lock, which is never
 * given back, until the process has ended. Test S20.
 */
void tmr_shutdown(int status)
{
    static pthread_mutex_t first = PTHREAD_MUTEX_INITIALIZER;

    atomic_store(&stopping, true);
    (void)pthread_mutex_lock(&first);
    if (attached != NULL) {
        (void)name_detach(attached, 0);
    }
    /* After this no replica is being spawned, and every one that exists is known. */
    worker_stop_spawning();
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];
        uint32_t gen;
        pid_t pid;

        (void)pthread_mutex_lock(&rp->mtx);
        gen = rp->spawned_gen;
        pid = rp->spawned_pid;
        (void)pthread_mutex_unlock(&rp->mtx);
        /* A process of an earlier generation was collected before the next one was ordered. */
        if (pid > 0 && gen == rp->gen && !rp->reaped) {
            (void)kill(pid, SIGKILL);
            (void)waitpid(pid, NULL, 0);
        }
    }
    if (status == 0) {
        keep_on_exit(); /* -k: nothing is left to take over, and the record says so */
    }
    (void)fflush(stdout);
    exit(status);
}

const char *tmr_mode_name(group_mode_t m)
{
    switch (m) {
    case MODE_STARTING:
        return "STARTING";
    case MODE_TRIPLEX:
        return "TRIPLEX";
    case MODE_DUPLEX:
        return "DUPLEX";
    default:
        return "SAFE_STOP";
    }
}

const char *tmr_restart_name(restart_policy_t r)
{
    switch (r) {
    case RESTART_RESYNC:
        return "resync";
    case RESTART_STATELESS:
        return "stateless";
    default:
        return "off";
    }
}

const char *tmr_contract_name(contract_t c)
{
    switch (c) {
    case CONTRACT_YES:
        return "yes";
    case CONTRACT_NO:
        return "no";
    case CONTRACT_NOT_ASKED:
        return "not_asked";
    default:
        return "unknown";
    }
}

void tmr_replica_name(char *buf, size_t size, int slot, uint32_t gen)
{
    snprintf(buf, size, "%s.r%d.g%u", g.service, slot, (unsigned)gen);
}

/*
 * Attaches the service name to the proxy's channel. Called once, when all
 * three replicas are healthy for the first time, so no client connects early.
 */
dispatch_t *tmr_dispatch(void)
{
    static dispatch_t *dpp;

    if (dpp == NULL) {
        dpp = dispatch_create_channel(g.chid, 0);
        if (dpp == NULL) {
            tmr_fatal("dispatch_create_channel: %s", strerror(errno));
        }
    }
    return dpp;
}

void tmr_serve(void)
{
    attached = name_attach(tmr_dispatch(), g.service, 0);
    if (attached == NULL) {
        tmr_fatal("name_attach(%s): %s", g.service, strerror(errno));
    }
    g.serving = true;
    tmr_log("serving name=%s mode=%s deadline_ms=%u restart=%s state_contract=%s resync_ms=%u restart_budget=%u "
            "start_ms=%u supervisor_prio=%d replica_prio=%d scrub_every=%u",
            g.service, tmr_mode_name(voter_mode()), g.deadline_ms, tmr_restart_name(g.restart),
            tmr_contract_name(g.contract), g.resync_ms, g.restart_budget, g.start_ms, g.supervisor_prio,
            g.replica_prio, g.scrub_every);
}

/* The handler only sends a pulse (MsgSendPulse()); the voter does the work when the pulse arrives. */
static void on_signal(int signo)
{
    int saved = errno;

    (void)MsgSendPulse(g.self_coid, -1, TMR_PULSE_SIGNAL, signo == SIGUSR1 ? TMR_SIG_STATS : TMR_SIG_QUIT);
    errno = saved;
}

static void usage(void)
{
    fprintf(stderr, "usage: tmr_proxy [-d <deadline ms>] [-r resync|stateless|off] [-R <resync deadline ms>]\n"
                    "                 [-n <restart budget>] [-t <start deadline ms>] [-P <supervisor prio>]\n"
                    "                 [-b <replica prio>] [-s <requests between scrubs>] [-u <uid>[:<gid>]]\n"
                    "                 [-k <record file>]\n"
                    "                 <service-name> <program> [args...]\n"
                    "  runs three replicas of <program>; each gets its own name as its last argument\n");
}

int main(int argc, char **argv)
{
    struct sigaction sa;
    struct _pulse p;
    pthread_mutexattr_t ma;
    sigset_t ctl;
    uid_t run_uid = TMR_DEFAULT_UID;
    gid_t run_gid = TMR_DEFAULT_GID;
    char why[160];
    const char *keep_path = NULL;
    bool test_hooks = false; /* -X */
    bool bad = false;
    int opt;

    g.deadline_ms = TMR_DEFAULT_DEADLINE_MS;
    g.start_ms = TMR_DEFAULT_START_MS;
    g.resync_ms = TMR_DEFAULT_RESYNC_MS;
    g.restart_budget = TMR_DEFAULT_RESTART_BUDGET;
    g.restart = RESTART_RESYNC;
    g.supervisor_prio = TMR_DEFAULT_SUPERVISOR_PRIO;
    g.replica_prio = TMR_DEFAULT_REPLICA_PRIO;
    g.scrub_every = TMR_DEFAULT_SCRUB_EVERY;
    /* getopt() stops at the first non-option, the service name, so the replica program keeps its own options. */
    while ((opt = getopt(argc, argv, "d:r:R:n:t:P:b:s:u:k:X")) != -1) {
        switch (opt) {
        case 'd':
            g.deadline_ms = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'r':
            if (strcmp(optarg, "resync") == 0) {
                g.restart = RESTART_RESYNC;
            } else if (strcmp(optarg, "stateless") == 0) {
                g.restart = RESTART_STATELESS;
            } else if (strcmp(optarg, "off") == 0) {
                g.restart = RESTART_OFF;
            } else {
                bad = true;
            }
            break;
        case 'R':
            g.resync_ms = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'n':
            g.restart_budget = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 't':
            g.start_ms = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'P':
            g.supervisor_prio = atoi(optarg);
            break;
        case 'b':
            g.replica_prio = atoi(optarg);
            break;
        case 's':
            g.scrub_every = (unsigned)strtoul(optarg, NULL, 10);
            break;
        case 'k':
            keep_path = optarg;
            break;
        case 'X': /* for the tests: act on TMR_TEST_WORKER_HOLD, and with -k also on TMR_TEST_TAKEOVER_DIE,
                   * TMR_TEST_KEEP_WAIT_MS and TMR_TEST_KEEP_PUT_MS (decision 56) */
            test_hooks = true;
            break;
        case 'u':
            if (tmr_parse_user(optarg, &run_uid, &run_gid) != 0) {
                fprintf(stderr, "tmr_proxy: -u %s: a user id and a group id as numbers, neither of them 0: "
                                "tmr_proxy does not run as root\n", optarg);
                bad = true;
            }
            break;
        default:
            bad = true;
            break;
        }
    }
    if (bad || argc - optind < 2 || g.deadline_ms == 0 || g.start_ms == 0 || g.resync_ms == 0 || g.restart_budget == 0
        || g.supervisor_prio < 1 || g.replica_prio < 1) {
        usage();
        return 2;
    }
    if (g.supervisor_prio > TMR_MAX_PRIO || g.replica_prio > TMR_MAX_PRIO) {
        fprintf(stderr, "tmr_proxy: a priority above %d needs the ability PRIORITY, which tmr_proxy does not keep\n",
                TMR_MAX_PRIO);
        return 2;
    }
    if (strlen(argv[optind]) > TMR_SERVICE_MAX) {
        fprintf(stderr, "tmr_proxy: %.40s...: the service name has %zu characters; it may have at most %u characters, "
                        "since each replica's name is the service's with up to 15 more\n",
                argv[optind], strlen(argv[optind]), TMR_SERVICE_MAX);
        return 2;
    }
    if (keep_path != NULL) {
        if (g.restart != RESTART_RESYNC) {
            fprintf(stderr, "tmr_proxy: -k needs -r resync: a state that cannot be given and taken cannot be taken over\n");
            return 2;
        }
        /* While the proxy is still root: the record is root's file. Ends the proxy if it must refuse. */
        keep_open(keep_path, argv[optind], test_hooks);
    }
    /*
     * Not root from here on, and no ability but the five the proxy needs (include/tmr/privilege.h, PLAN 6.13).
     * Before anything is created: the channel, the files and the replicas all belong to that user.
     */
    if (tmr_drop_root(TMR_ROLE_PROXY, run_uid, run_gid, why, sizeof why) != 0) {
        fprintf(stderr, "tmr_proxy: fatal: cannot give up root and the abilities the proxy does not need: %s\n", why);
        return 1;
    }
    g.service = argv[optind];
    g.svc_argv = &argv[optind + 1];
    g.svc_argc = argc - optind - 1;
    g.contract = g.restart == RESTART_RESYNC ? CONTRACT_UNKNOWN : CONTRACT_NOT_ASKED;
    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    (void)signal(SIGPIPE, SIG_IGN);
    (void)pthread_setname_np(pthread_self(), "voter");
    log_init();
    g.test_hooks = test_hooks;
    if (test_hooks) {
        /* A proxy that can be made to die by its environment says so where an operator looks. */
        tmr_warn("test: -X was given: the hooks of the tests are armed (TMR_TEST_WORKER_HOLD is acted on, and with "
                 "-k also TMR_TEST_TAKEOVER_DIE, TMR_TEST_KEEP_WAIT_MS and TMR_TEST_KEEP_PUT_MS). Not for a proxy "
                 "that is in service");
    }
    worker_test_init(); /* before any worker runs; without -X it reads nothing */
    tmr_log("not root: uid=%d gid=%d abilities=%s%s%s", (int)getuid(), (int)getgid(), tmr_role_abilities(TMR_ROLE_PROXY),
            getenv("TMR_TEST_WITHOUT") != NULL ? " test: without " : "",
            getenv("TMR_TEST_WITHOUT") != NULL ? getenv("TMR_TEST_WITHOUT") : "");
    tmr_log("security policy: %s", tmr_policy_typed()
                ? "in force; this process has its type from it (tmr_proxy_t), and what it starts has the replicas' (tmr_replica_t)"
                : "none that names the proxy; no process here has a type");

    /*
     * The job FIFOs and the published state are shared between threads of
     * different priorities: priority inheritance, set explicitly.
     */
    (void)pthread_mutexattr_init(&ma);
    if (pthread_mutexattr_setprotocol(&ma, PTHREAD_PRIO_INHERIT) != 0) {
        tmr_fatal("pthread_mutexattr_setprotocol(PTHREAD_PRIO_INHERIT) failed");
    }
    (void)pthread_mutex_init(&g.pub_mtx, &ma);
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];

        rp->slot = i;
        (void)pthread_mutex_init(&rp->mtx, &ma);
        (void)pthread_cond_init(&rp->cv, NULL);
        rp->ctl_reply = malloc(TMR_STATE_MAX); /* a state as a replica gives it (resync.c) */
        if (rp->ctl_reply == NULL) {
            tmr_fatal("out of memory");
        }
    }
    (void)pthread_mutexattr_destroy(&ma);

    /*
     * The channel clients will find under the service name. The flags are the
     * ones the name_attach() documentation gives for the channel it creates. The name is
     * attached later, when the replicas are up, so no client connects early.
     */
    g.chid = ChannelCreate(_NTO_CHF_UNBLOCK | _NTO_CHF_DISCONNECT | _NTO_CHF_COID_DISCONNECT);
    if (g.chid == -1) {
        tmr_fatal("ChannelCreate: %s", strerror(errno));
    }
    g.self_coid = ConnectAttach(0, 0, g.chid, _NTO_SIDE_CHANNEL, 0);
    if (g.self_coid == -1) {
        tmr_fatal("ConnectAttach to own channel: %s", strerror(errno));
    }
    /* Learn how the proxy's own connection is identified in a pulse, to tell its pulses from a client's. */
    if (MsgSendPulse(g.self_coid, -1, TMR_PULSE_SIGNAL, TMR_SIG_NONE) == -1
        || MsgReceivePulse(g.chid, &p, sizeof p, NULL) == -1) {
        tmr_fatal("pulse to own channel: %s", strerror(errno));
    }
    g.self_scoid = p.scoid;
    deadline_init();
    lifecycle_watch_deaths();
    lifecycle_init();

    for (int i = 0; i < TMR_WINDOW; i++) {
        request_t *rq = &g.request[i];

        rq->req = malloc(TMR_MAX_REQUEST);
        for (int s = 0; s < TMR_SLOTS; s++) {
            rq->reply[s] = malloc(TMR_MAX_REPLY);
            if (rq->reply[s] == NULL) {
                tmr_fatal("out of memory");
            }
        }
        if (rq->req == NULL) {
            tmr_fatal("out of memory");
        }
    }

    /* The control signals are handled by this thread only; the other threads start with them blocked. */
    (void)sigemptyset(&ctl);
    (void)sigaddset(&ctl, SIGTERM);
    (void)sigaddset(&ctl, SIGINT);
    (void)sigaddset(&ctl, SIGUSR1);
    (void)pthread_sigmask(SIG_BLOCK, &ctl, NULL);

    /* -k: one proxy for this group; then what the record says, the survivors' answers and the verdict. */
    keep_begin(keep_on() ? tmr_dispatch() : NULL);

    /* The status device first, so the group can be watched while it forms. */
    status_publish();
    status_start();
    for (int i = 0; i < TMR_SLOTS; i++) {
        replica_t *rp = &g.replica[i];
        int rc = pthread_create(&rp->thread, NULL, worker_main, rp);

        if (rc != 0) {
            tmr_fatal("pthread_create: %s", strerror(rc));
        }
    }

    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGTERM, &sa, NULL);
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGUSR1, &sa, NULL);
    (void)pthread_sigmask(SIG_UNBLOCK, &ctl, NULL);

    /* The voter starts the replicas and attaches the service name once all three are healthy. */
    voter_run();
}
