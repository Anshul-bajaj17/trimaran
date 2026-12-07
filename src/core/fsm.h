/*
 * Replica lifecycle: the state of one replica slot and the restart budget.
 *
 * Pure C11 with no QNX headers, so it is unit-tested on the build host
 * (tests/host/test_fsm.c). The states and transitions are the two tables of
 * PLAN.md section 2.6. Every (state, event) pair that is not in the table
 * below is refused and changes nothing.
 *
 *   state       event      next state   what the caller must do
 *   DOWN        START      RESTARTING   SPAWN    (a start is left in the budget)
 *   DOWN        START      FAILED       GAVE_UP  (the budget is used up)
 *   RESTARTING  CONNECTED  RESYNCING
 *   RESTARTING  FAULT      FAULTY       KILL
 *   RESYNCING   RESYNC_OK  HEALTHY      JOINED
 *   RESYNCING   FAULT      FAULTY       KILL
 *   HEALTHY     PROVED     HEALTHY               (and the budget is full again)
 *   HEALTHY     SUSPECT    SUSPECT
 *   HEALTHY     FAULT      FAULTY       KILL, LEFT
 *   SUSPECT     CLEARED    HEALTHY
 *   SUSPECT     FAULT      FAULTY       KILL, LEFT
 *   FAULTY      GONE       DOWN
 *   FAILED      RESET      DOWN                  (and the budget is full again)
 *
 * The budget: a slot may be started `budget` times in a row without one of
 * those replicas proving itself, which means giving the answer that was
 * decided for a request. The next START after that leaves it FAILED until
 * an operator resets it. A promotion alone gives nothing back: a replica
 * that comes up every time and answers wrongly every time must run out of
 * starts too.
 */
#ifndef TMR_FSM_H
#define TMR_FSM_H

#include <stdbool.h>

typedef enum {
    LC_DOWN = 0,   /* no process */
    LC_RESTARTING, /* spawned; its worker is connecting */
    LC_RESYNCING,  /* connected; state is being installed and verified */
    LC_HEALTHY,    /* in the voting set */
    LC_SUSPECT,    /* in the voting set, but it differed from the only other answer so far */
    LC_FAULTY,     /* excluded and killed; waiting for its death and for its worker to let go */
    LC_FAILED,     /* restart budget used up; left down until an operator reset */
    LC_STATE_COUNT
} lc_state_t;

typedef enum {
    LC_EV_START = 0, /* the group wants this slot running */
    LC_EV_CONNECTED, /* the worker has spawned the replica and connected to it */
    LC_EV_RESYNC_OK, /* its state is installed and verified; at once if there is no state to install */
    LC_EV_SUSPECT,   /* its answer differs from the only other answer so far */
    LC_EV_CLEARED,   /* the third answer agreed with it */
    LC_EV_FAULT,     /* wrong answer, missed deadline, failed send, death, failed start or failed resync */
    LC_EV_GONE,      /* its death is confirmed and its worker is idle with the connection detached */
    LC_EV_RESET,     /* operator reset */
    LC_EV_PROVED,    /* it gave the answer that was decided for a request */
    LC_EVENT_COUNT
} lc_event_t;

/* What the caller must do after a step. */
#define LC_ACT_SPAWN   0x01u /* have the worker start a new generation */
#define LC_ACT_KILL    0x02u /* SIGKILL the process and tell the worker this generation is finished with */
#define LC_ACT_JOINED  0x04u /* the replica entered the voting set */
#define LC_ACT_LEFT    0x08u /* the replica left the voting set */
#define LC_ACT_GAVE_UP 0x10u /* the slot is FAILED */

typedef struct {
    lc_state_t state;
    unsigned   budget;   /* starts allowed in a row without the replica proving itself */
    unsigned   attempts; /* starts since the slot last proved itself, or since the last reset */
} lc_t;

typedef struct {
    bool       valid;   /* false: the event cannot happen in this state; nothing was changed */
    lc_state_t from;
    lc_state_t to;
    unsigned   actions; /* LC_ACT_* */
} lc_step_t;

/* A slot begins DOWN with its budget unused. */
void lc_init(lc_t *lc, unsigned budget);

lc_step_t lc_step(lc_t *lc, lc_event_t ev);

/* True for the states whose answers are voted on: HEALTHY and SUSPECT. */
bool lc_votes(lc_state_t s);

const char *lc_state_name(lc_state_t s);
const char *lc_event_name(lc_event_t ev);

#endif
