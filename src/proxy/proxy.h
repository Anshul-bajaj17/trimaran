/*
 * tmr_proxy: shared declarations. Architecture: PLAN.md section 2.
 *
 * Threads and who owns what:
 *   voter (the main thread)  the only receiver and the only replier. Owns the
 *                            group state, the request table, every vote and
 *                            every replica's lifecycle. Never sends to a
 *                            replica, spawns one or opens its name.
 *   worker, one per slot     spawns its replica when the voter orders a new
 *                            generation, connects to it, and sends it jobs
 *                            one at a time in FIFO order.
 *   status                   resource manager for /dev/tmr/<group>/status.
 *                            Reads a copy of the state that the voter
 *                            publishes; changes nothing.
 * A worker and the voter share one replica's FIFO, the orders for that
 * worker, its control message and the result fields of a job; all are
 * guarded by that replica's mutex. The status thread and the voter share
 * g.pub, guarded by g.pub_mtx.
 *
 * Stage 6 version: forward and vote, request deadlines, process-death
 * detection, client priority, the replica lifecycle with restart, the
 * state resync of PLAN section 3 (a restarted replica is given the state of
 * the two others before it votes again) and the state scrub of PLAN 3.5
 * (the three states are compared every so many requests); both in resync.c.
 */
#ifndef TMR_PROXY_H
#define TMR_PROXY_H

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>
#include <sys/types.h>

#include "fsm.h"
#include "tmr/privilege.h"
#include "tmr/protocol.h"
#include "vote.h"

#define TMR_SLOTS       VOTE_SLOTS
#define TMR_WINDOW      4      /* requests that may be open at the same time (PLAN 2.3) */
#define TMR_MAX_REQUEST 4096u  /* largest client request, bytes */
#define TMR_MAX_REPLY   4096u  /* largest reply, bytes */
/* The longest service name; each replica's name is the service's with ".r<slot>.g<generation>" after it, up to
 * 15 characters more (".r2.g4294967295"), and TMR_NAME_MAX has room for both and the NUL (decision 59). */
#define TMR_SERVICE_MAX 96u
#define TMR_NAME_MAX    (TMR_SERVICE_MAX + 16u)

/* Defaults; each has a command-line option (see main.c). The values are configuration, not claims. */
#define TMR_DEFAULT_DEADLINE_MS     100u  /* a replica that has not answered a request by then is faulty */
#define TMR_DEFAULT_START_MS        2000u /* a replica that is not connected that long after its start is faulty */
#define TMR_DEFAULT_RESYNC_MS       1000u /* a state copy that is not finished that long after it began is given up */
#define TMR_DEFAULT_RESTART_BUDGET  5u    /* starts in a row without a right answer before a slot is FAILED */
#define TMR_DEFAULT_SUPERVISOR_PRIO 50    /* priority of deadline and death pulses; above the clients */
#define TMR_DEFAULT_REPLICA_PRIO    5     /* base priority of a replica; the worker sends a request at its client's */
#define TMR_DEFAULT_SCRUB_EVERY     0u    /* requests between two scrubs of the state; 0: no scrub (-s) */

/* Pulses the proxy sends to its own channel. */
#define TMR_PULSE_DONE         (_PULSE_CODE_MINAVAIL + 1) /* worker: finished with a job. Value: tmr_pack() */
#define TMR_PULSE_CONNECTED    (_PULSE_CODE_MINAVAIL + 2) /* worker: replica started and connected. tmr_pack(); seq: TMR_PING_* */
#define TMR_PULSE_START_FAILED (_PULSE_CODE_MINAVAIL + 3) /* worker: replica did not start. tmr_pack() */
#define TMR_PULSE_SIGNAL       (_PULSE_CODE_MINAVAIL + 4) /* signal handler. Value: TMR_SIG_* */
#define TMR_PULSE_DEADLINE     (_PULSE_CODE_MINAVAIL + 5) /* the deadline timer expired */
#define TMR_PULSE_PROC_DEATH   (_PULSE_CODE_MINAVAIL + 6) /* the process-death notification (lifecycle.c) */
#define TMR_PULSE_SPAWNED      (_PULSE_CODE_MINAVAIL + 7) /* worker: the replica's process exists. tmr_pack() */
#define TMR_PULSE_WORKER_IDLE  (_PULSE_CODE_MINAVAIL + 8) /* worker: finished with a generation. tmr_pack() */
#define TMR_PULSE_CTL_DONE     (_PULSE_CODE_MINAVAIL + 9) /* worker: finished with a control message. tmr_pack(); seq: its id */
#define TMR_PULSE_OPERATOR     (_PULSE_CODE_MINAVAIL + 10) /* status thread: a command written to the ctl file. Value: tmr_op() */

/* The operator's commands (the ctl file, PLAN 2.8). The pulse value carries the command and, for restart, the slot. */
#define TMR_OP_RESET   1 /* "reset": a FAILED slot is tried again; a group in SAFE_STOP is formed anew */
#define TMR_OP_RESTART 2 /* "restart <slot>": that replica is replaced */
#define TMR_OP_PROGRAM 3 /* "program <slot> <path>": the slot's next generation is started from that program. The path
                            does not fit a pulse: the status thread leaves it in g.program_asked[slot] */

/* The longest path "program <slot> <path>" takes, with its end. */
#define TMR_PROGRAM_MAX 256
static inline long tmr_op(int cmd, int slot)
{
    return (long)(((unsigned)slot << 8) | (unsigned)cmd);
}

#define TMR_SIG_NONE  0
#define TMR_SIG_QUIT  1 /* SIGTERM, SIGINT: print the statistics, stop the replicas, exit */
#define TMR_SIG_STATS 2 /* SIGUSR1: print the statistics */

/* What a replica answered to the PING its worker sent it after connecting. Carried in the CONNECTED pulse. */
#define TMR_PING_NOT_ASKED   0 /* no PING is sent unless the restart policy is "resync" */
#define TMR_PING_CONTRACT    1 /* answered as libtmr_replica answers: the replica can give and take its state */
#define TMR_PING_NO_CONTRACT 2 /* answered with an error or with something else: it cannot */

/* Reasons carried in a FAIL outcome. They only appear in the log. */
#define TMR_FAIL_SEND         1 /* MsgSend() failed and the connection is dead */
#define TMR_FAIL_REPLICA_DOWN 2 /* the replica was taken out of the group while the request was open */
#define TMR_FAIL_DEADLINE     3 /* no answer by the request deadline */

/* How a fault was found. Counted separately in the statistics. */
typedef enum {
    FAULT_CRASH,
    FAULT_TIMEOUT,
    FAULT_MISMATCH,
    FAULT_SCRUB,
    FAULT_OPERATOR /* not a fault: the operator has asked for the replica to be replaced ("restart <slot>") */
} fault_route_t;

/* How a replica that was taken out comes back (-r). */
typedef enum {
    RESTART_OFF = 0,   /* it does not: it stays DOWN */
    RESTART_STATELESS, /* it is restarted and rejoins once connected. Only right for a service without state */
    RESTART_RESYNC     /* it is restarted and given the state of the two others (PLAN section 3). The default */
} restart_policy_t;

/* Can the replicas give and take their state? Found out with PING while the group forms. */
typedef enum {
    CONTRACT_UNKNOWN = 0, /* the group is still forming */
    CONTRACT_YES,         /* all three answered PING: a replica that is taken out can be resynced */
    CONTRACT_NO,          /* at least one did not: nothing can be copied, so nothing is restarted */
    CONTRACT_NOT_ASKED    /* the restart policy is not "resync" */
} contract_t;

/*
 * A pulse value is 64 bits wide in QNX 8.0. It carries the slot (8 bits),
 * the replica generation (16 bits) and the request sequence number (40 bits).
 */
static inline long tmr_pack(int slot, uint32_t gen, uint64_t seq)
{
    return (long)(((uint64_t)slot << 56) | ((uint64_t)(gen & 0xFFFFu) << 40) | (seq & 0xFFFFFFFFFFull));
}
static inline int tmr_pack_slot(long v)
{
    return (int)((uint64_t)v >> 56);
}
static inline uint32_t tmr_pack_gen(long v)
{
    return (uint32_t)(((uint64_t)v >> 40) & 0xFFFFu);
}
static inline uint64_t tmr_pack_seq(long v)
{
    return (uint64_t)v & 0xFFFFFFFFFFull;
}

typedef enum { MODE_STARTING, MODE_TRIPLEX, MODE_DUPLEX, MODE_SAFE_STOP } group_mode_t;

/* One client request while it is open. */
typedef struct {
    bool     in_use;
    bool     replied;     /* the client has been answered, with the voted reply or a refusal */
    uint64_t seq;
    rcvid_t  rcvid;
    int      priority;    /* the client's priority; the worker sends the request at it */
    uint64_t deadline_ns; /* CLOCK_MONOTONIC time by which every replica must have answered */
    size_t   req_len;
    size_t   reply_len;   /* min(the client's reply buffer, TMR_MAX_REPLY) */
    unsigned handed;      /* bit i: a job for this request was queued to worker i */
    uint32_t gen[TMR_SLOTS]; /* the generation of slot i it was queued for */
    unsigned released;    /* bit i: worker i has reported that it is finished with it */
    vote_t   vote;
    uint8_t *req;         /* TMR_MAX_REQUEST bytes; also the voter's receive buffer */
    uint8_t *reply[TMR_SLOTS]; /* TMR_MAX_REPLY bytes each; zero-filled before the send */
    /* Written by worker i, read by the voter after that worker's DONE pulse. Guarded by replica i's mutex. */
    long     send_rc[TMR_SLOTS];
    int      send_errno[TMR_SLOTS];
    bool     send_dead[TMR_SLOTS]; /* the send failed and the connection to the replica is dead */
    uint64_t done_ns[TMR_SLOTS];   /* when worker i had the replica's answer (CLOCK_MONOTONIC); 0: not yet */
    uint32_t done_gen[TMR_SLOTS];  /* the generation that answer is of */
} request_t;

typedef struct {
    int slot;

    /* Owned by the voter. */
    lc_t     lc;                /* lifecycle state and restart budget (src/core/fsm.h) */
    uint32_t gen;               /* the generation ordered last; 0 before the first start */
    pid_t    pid;               /* that generation's process; 0 while the voter knows of none */
    bool     reaped;            /* that process has ended and waitpid() has collected it */
    bool     worker_idle;       /* the worker has reported that it is finished with that generation */
    bool     reset_pending;     /* the group is being formed anew and this slot has not begun again yet */
    uint64_t start_deadline_ns; /* RESTARTING: connected by then, or faulty. 0: no deadline is running */
    char     name[TMR_NAME_MAX];
    uint64_t starts;            /* generations ordered for this slot */
    uint64_t agreed;            /* requests for which this slot gave the decided answer */
    int      ping;              /* what that generation answered to PING: TMR_PING_* */
    bool     ctl_outstanding;   /* a control message was handed to the worker and its CTL_DONE has not come */
    uint64_t ctl_id;            /* that message's id */
    unsigned ctl_op;            /* TMR_CTL_GET_STATE, TMR_CTL_SET_STATE or TMR_CTL_DIGEST */
    uint64_t ctl_deadline_ns;   /* answered by then, or the replica is faulty. 0: acted on already */
    uint8_t *ctl_reply;         /* TMR_STATE_MAX bytes: what the replica answered. The worker's while outstanding */

    /* Owned by the worker. */
    pthread_t thread;

    /* Shared by the voter and the worker, guarded by mtx. */
    pthread_mutex_t mtx; /* priority-inheritance protocol, set explicitly */
    pthread_cond_t  cv;
    uint32_t        want_gen;    /* voter: start this generation */
    uint32_t        retire_gen;  /* voter: this generation is finished with; let go of it and say so */
    uint32_t        spawned_gen; /* worker: the generation spawned_pid belongs to */
    pid_t           spawned_pid; /* worker: its process; 0 if it could not be spawned */
    request_t      *fifo[TMR_WINDOW];
    unsigned        head;
    unsigned        count;
    /*
     * The program this slot's next generation is started from, if the operator has named one
     * ("program <slot> <path>"; PLAN 14.1); empty: the program of the proxy's command line.
     * Written by the voter, read by the worker when it starts a generation and by the status thread.
     */
    char            program[TMR_PROGRAM_MAX];
    struct {                      /* one control message at a time (resync.c) */
        bool           pending;   /* voter: to be sent */
        uint64_t       id;
        unsigned       op;
        const uint8_t *payload;   /* SET_STATE: the state, which stays untouched until CTL_DONE */
        size_t         payload_len;
        long           rc;        /* worker: what MsgSendv() returned */
        int            err;       /* worker: errno if that was -1 */
        bool           dead;      /* worker: it failed and the connection is dead, or it was never sent */
    } ctl;
} replica_t;

typedef struct {
    uint64_t received;        /* client messages taken from the channel */
    uint64_t voted;           /* answered with a result two replicas agreed on */
    uint64_t no_majority;     /* answered EIO because no two replicas agreed */
    uint64_t refused;         /* answered EIO because the group is in SAFE_STOP */
    uint64_t rejected;        /* answered ENOSYS, EMSGSIZE or EPERM without being sent to the replicas */
    uint64_t faults_detected; /* replicas taken out of the voting set */
    uint64_t faults_masked;   /* of those, the ones that left two healthy replicas to answer */
    uint64_t pulses_dropped;  /* pulses in the proxy's code range that did not come from the proxy */
    uint64_t unblock_ignored; /* _PULSE_CODE_UNBLOCK for a request already in flight (PLAN 2.3) */
    uint64_t detect_crash;    /* faults found by a failed send or the process-death pulse */
    uint64_t detect_timeout;  /* faults found by the request deadline */
    uint64_t detect_mismatch; /* faults found by the vote: an answer that differed */
    uint64_t suspects;        /* times a replica was SUSPECT until the third answer came */
    uint64_t starts;          /* replica generations ordered, the first three included */
    uint64_t restarts;        /* replicas that came back into the voting set of a serving group */
    uint64_t starts_failed;   /* starts that ended before the replica was promoted */
    uint64_t replicas_failed; /* slots given up on: restart budget used up */
    uint64_t resyncs_started;   /* times intake was closed to bring a restarted replica up to date */
    uint64_t resyncs_completed; /* of those, the ones that ended with the replica promoted */
    uint64_t resyncs_aborted;   /* and the ones that were given up */
    uint64_t snapshot_mismatch; /* resyncs given up because the two healthy replicas gave different states */
    uint64_t detect_scrub;      /* faults found by the scrub: a state whose digest differed from the two others' */
    uint64_t scrubs_started;    /* times intake was closed to compare the states of the three replicas */
    uint64_t scrubs_completed;  /* of those, the ones in which the digests were compared */
    uint64_t scrubs_aborted;    /* and the ones given up: fewer than two digests were left to compare */
    uint64_t scrub_mismatch;    /* scrubs that lost a replica on the way and found the two others to differ */
    uint64_t ctl_accepted;      /* commands written to the ctl file that the voter carried out */
    uint64_t ctl_refused;       /* and those it refused, because the group was not in a state for them */
    uint64_t operator_restarts; /* healthy replicas taken out by "restart <slot>" */
    uint64_t group_resets;      /* times a group in SAFE_STOP was formed anew by "reset" */
} stats_t;

/* What the status device shows. Written by the voter, read by the status thread; guarded by g.pub_mtx. */
typedef struct {
    group_mode_t mode;
    bool         reforming;
    contract_t   contract;
    int          resync_step; /* as resync_step() gives it */
    int          resync_slot; /* -1 if no resync is going on */
    uint64_t     next_seq;
    stats_t      stats;
    struct {
        lc_state_t state;
        uint32_t   gen;
        pid_t      pid;
        unsigned   attempts;
        uint64_t   starts;
        uint64_t   agreed;
    } replica[TMR_SLOTS];
} status_pub_t;

typedef struct {
    const char      *service;  /* the name clients open; also the group's name */
    char           **svc_argv; /* the replica program and its arguments */
    int              svc_argc;
    unsigned         deadline_ms;
    unsigned         start_ms;
    unsigned         resync_ms;
    unsigned         restart_budget;
    unsigned         scrub_every; /* -s: compare the three states every this many requests; 0: never */
    restart_policy_t restart;
    int              supervisor_prio;
    int              replica_prio;

    int chid;
    int self_coid;  /* the proxy's connection to its own channel, for pulses */
    int self_scoid; /* how that connection appears in a received pulse */

    replica_t replica[TMR_SLOTS];
    request_t request[TMR_WINDOW];

    /*
     * "program <slot> <path>" on its way from the status thread to the voter: the path, and whether one
     * is waiting. Guarded by pub_mtx. The status thread refuses a second one for a slot while the first
     * has not been taken, so a path is never changed under the voter.
     */
    char program_asked[TMR_SLOTS][TMR_PROGRAM_MAX];
    bool program_waiting[TMR_SLOTS];
    uint64_t  next_seq;
    unsigned  undecided; /* open requests the client has not been answered for */
    bool      test_hooks; /* -X was given: said in the log and on the status device */
    bool      serving;   /* the service name is attached: all three replicas were healthy once */
    bool      safe_stop; /* fewer than two replicas were left to vote; requests are refused from then on */
    bool      reforming; /* in SAFE_STOP, after the operator's reset: three new replicas are being started */
    contract_t contract; /* whether a replica can be given the state; settled when the group begins to serve */
    uint64_t  ctl_seq;   /* id of the control message sent last */
    stats_t   stats;

    pthread_mutex_t pub_mtx; /* priority-inheritance protocol, set explicitly */
    status_pub_t    pub;
} proxy_t;

extern proxy_t g;

/* main.c */
void tmr_shutdown(int status) __attribute__((noreturn));
bool tmr_stopping(void);              /* tmr_shutdown() has been called: the proxy is ending */
void tmr_serve(void); /* attach the service name; from then on clients can connect */
dispatch_t *tmr_dispatch(void); /* the dispatch handle of the proxy's channel, for the names attached to it */
const char *tmr_mode_name(group_mode_t m);
const char *tmr_restart_name(restart_policy_t r);
const char *tmr_contract_name(contract_t c);
void tmr_replica_name(char *buf, size_t size, int slot, uint32_t gen);

/* log.c: every line goes to stdout and to slog2 */
void log_init(void);
void tmr_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));   /* severity INFO */
void tmr_warn(const char *fmt, ...) __attribute__((format(printf, 1, 2)));  /* WARNING: faults and refusals */
void tmr_fatal(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));

/* voter.c */
void voter_run(void) __attribute__((noreturn));
group_mode_t voter_mode(void);
void voter_print_stats(void);
bool voter_idle(void); /* no request is open: none is in flight on any replica */
void voter_condemn(int slot, fault_route_t route, const char *why); /* a voting replica is faulty; taken out next */

/* worker.c */
void *worker_main(void *arg);
void worker_stop_spawning(void); /* for shutdown: returns when no spawn is in flight; none starts afterwards */
void worker_test_init(void);     /* main(), once -X is known: the test hook TMR_TEST_WORKER_HOLD, with -k or without */

/* deadline.c: one timer for the earliest pending deadline (PLAN 2.5) */
void deadline_init(void);
uint64_t deadline_now(void);         /* CLOCK_MONOTONIC, nanoseconds */
void deadline_arm(uint64_t when_ns); /* 0: nothing is pending */
void deadline_fired(void);           /* the voter has received the timer's pulse */

/* lifecycle.c: the life of each replica (PLAN 2.6). Voter thread only. */
void lifecycle_init(void);
void lifecycle_watch_deaths(void);
unsigned lifecycle_voting(void);  /* how many replicas are in the voting set */
unsigned lifecycle_reap(void);    /* collect dead replicas; returns the slots that died while voting */
void lifecycle_suspect(int slot);
void lifecycle_cleared(int slot);
void lifecycle_take_out(int slot, fault_route_t route, const char *why, uint64_t seq);
void lifecycle_fail_start(int slot, const char *why); /* a replica that is not promoted yet has failed */
void lifecycle_promote(int slot);                     /* RESYNCING -> HEALTHY */
void lifecycle_proved(int slot);                      /* it gave the decided answer of a request */
unsigned lifecycle_on_worker(int code, long value); /* SPAWNED, CONNECTED, START_FAILED, WORKER_IDLE */
void lifecycle_deadline(uint64_t now);          /* start deadlines that have passed */
uint64_t lifecycle_next_deadline(void);         /* the earliest start deadline, or 0 */
void lifecycle_maintain(void);                  /* start what should be running; begin serving when ready */
void lifecycle_reform(void);                    /* operator: form a group that is in SAFE_STOP anew, from three new replicas */
unsigned lifecycle_reset_failed(int slot);      /* operator: FAILED slots (that one, or all if -1) may be started again; how many */

/* resync.c: bringing a restarted replica up to date (PLAN section 3). Voter thread only. */
#define RESYNC_IDLE     0
#define RESYNC_DRAIN    1 /* R3, R4: intake is closed; waiting for the open requests to finish */
#define RESYNC_SNAPSHOT 2 /* R5: waiting for the state of the two healthy replicas */
#define RESYNC_INSTALL  3 /* R6: waiting for the new replica to take the state */
#define RESYNC_VERIFY   4 /* R6: waiting for the new replica to give it back */
#define RESYNC_SCRUB_DRAIN  5 /* a scrub: intake is closed; waiting for the open requests to finish */
#define RESYNC_SCRUB_DIGEST 6 /* a scrub: waiting for the digest of each replica's state */
void resync_maintain(void);            /* begin a resync or a scrub if one is due; go on from the drain when it is over */
bool resync_scrubbing(void);           /* a scrub is going on */
void resync_scrub_restart(void);       /* count the requests to the next scrub from here */
bool resync_busy(void);                /* intake must stay closed */
int resync_step(void);                 /* RESYNC_* */
int resync_slot(void);                 /* the slot being resynced, or -1 */
const char *resync_step_name(int step);
void resync_on_ctl_done(long value);   /* a worker has finished with a control message */
void resync_deadline(uint64_t now);    /* resync deadlines that have passed */
uint64_t resync_next_deadline(void);   /* the earliest of them, or 0 */
void resync_replica_lost(int slot, const char *why); /* lifecycle: this replica's start has just failed */
void resync_donor_lost(int slot);      /* lifecycle: this replica has just been taken out of the voting set */

/*
 * keep.c: -k <record>, a proxy that is started again takes the state back from the replicas the proxy
 * before it left (PLAN 13.13). Without -k each of these returns at once: false, 0, or what it was given.
 */
bool keep_on(void);
void keep_open(const char *path, const char *service, bool test_hooks); /* main(), still root: opens the record, or ends the proxy */
void keep_begin(dispatch_t *dpp);      /* main(): the lock, the start the record asks for, the read and the verdict */
bool keep_latched(void);               /* the proxy began in SAFE_STOP and has not been reset */
bool keep_installing(void);            /* a take-over: new replicas are given the state before the group serves */
void keep_connected(int slot);         /* lifecycle: a new replica of a take-over is connected */
void keep_replica_lost(int slot);      /* lifecycle: this replica's start has just failed */
bool keep_on_ctl_done(long value);     /* voter: a control message is finished with; false: not the take-over's */
void keep_gate(void);                  /* lifecycle: all three vote and the name is about to be attached */
void keep_note_start(int slot, uint32_t gen);          /* lifecycle: a generation is about to be ordered */
void keep_note_pid(int slot, uint32_t gen, pid_t pid); /* lifecycle: its pid is known, or (0) it is gone */
void keep_owners(void);                /* lifecycle: the voting set has changed */
void keep_decided(void);               /* voter: a request has been decided */
void keep_latch(const char *reason);   /* SAFE_STOP is written to the record, before the first refusal */
void keep_before_reform(void);         /* voter: the operator's reset of a latched group begins */
void keep_reformed(void);              /* lifecycle: that reset has given the group three new replicas */
void keep_on_fatal(void);              /* log.c: the proxy ends by an error of its own */
void keep_on_exit(void);               /* main.c: the proxy ends in order, its replicas stopped */
size_t keep_status(char *buf, size_t size);            /* statusdev.c: the option's lines */
unsigned keep_test_slots(uint64_t received, uint64_t seq, unsigned set); /* the test hook request:<n>:<slots> */
void keep_test_released(uint64_t seq, unsigned handed, unsigned released);
void keep_abandon(const char *what, int err); /* -k: the proxy's own channel is gone; ends the process, no latch */
int keep_test_pulse_fails(void); /* the test hook pulse:<n>[:<errno>]: the error, or 0 */
void keep_test_refusal(void); /* the test hook refusal: after the latch, before the refusal */

/* statusdev.c: /dev/tmr/<group>/status (PLAN 2.8) */
void status_publish(void); /* voter: copy the current state to where the status thread reads it */
void status_start(void);

#endif
