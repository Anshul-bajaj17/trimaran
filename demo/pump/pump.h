/*
 * The infusion pump simulation: messages and models. PLAN.md 6.8.
 *
 * A simulation, written to show the proxy in front of a second service. It
 * is not a medical device, is not based on any device, and is not written
 * to any standard.
 *
 * Pure C11, no QNX headers: dose_svc, pump_sim, pumpctl and pump_dash use
 * it on the target, and tests/host/test_pump.c on the build host.
 *
 * The dose service holds the prescription (a volume and a rate) and its own
 * count of the volume delivered so far, which it adds up from the flow the
 * pump measures and sends with each request. Each tick it answers with the
 * rate to run. The pump (the plant) keeps the true volume delivered. All
 * arithmetic is integer, so three replicas of the service, and the client's
 * own copy of it (the oracle), give the same answer to the bit.
 *
 * Units: microlitres (uL); a rate is microlitres per tick. One tick is
 * PUMP_TICK_S seconds of simulated time.
 */
#ifndef TMR_PUMP_H
#define TMR_PUMP_H

#include <stdint.h>

/* ---- The dose service's messages ----------------------------------------- */

#define DOSE_MSG_TYPE 0x0600u /* above _IO_MAX (0x1FF), and not the proxy's control type */
#define DOSE_OP_STEP  1u

typedef struct {
    uint16_t type;    /* DOSE_MSG_TYPE */
    uint16_t op;      /* DOSE_OP_STEP */
    uint32_t tick;    /* 1, 2, 3, ... */
    int32_t  flow_ul; /* the volume the pump measured during the last tick (0 on the first) */
    uint32_t zero;    /* 0 */
} dose_req_t;

typedef struct {
    uint32_t tick;    /* the tick this answers */
    int32_t  rate_ul; /* the rate to run this tick */
    int32_t  phase;   /* DOSE_PHASE_* */
    uint32_t zero;    /* 0 */
} dose_rep_t;

#define DOSE_PHASE_RAMP  0 /* the rate is stepped up to the prescribed one */
#define DOSE_PHASE_RUN   1
#define DOSE_PHASE_TAPER 2 /* the last of the volume, at a falling rate */
#define DOSE_PHASE_DONE  3 /* the prescription is delivered: rate 0 from now on */

/* The state the service keeps from one request to the next; what the proxy copies to a new replica. */
typedef struct {
    uint32_t tick;         /* last tick answered, 0 before the first */
    int32_t  phase;        /* DOSE_PHASE_* */
    int32_t  rx_volume_ul; /* the prescription: the volume to deliver */
    int32_t  rx_rate_ul;   /* the prescription: the rate, per tick */
    int32_t  delivered_ul; /* the volume delivered so far, by the service's own count */
    int32_t  rate_ul;      /* the rate it answered last */
} dose_state_t;

_Static_assert(sizeof(dose_req_t) == 16, "dose_req_t must have no padding");
_Static_assert(sizeof(dose_rep_t) == 16, "dose_rep_t must have no padding");
_Static_assert(sizeof(dose_state_t) == 24, "dose_state_t must have no padding");
#define DOSE_STATE_BITS 192

/* The prescription every service starts with: 50 mL at 125 uL a tick (45 mL/h at 10 s a tick). */
#define PUMP_RX_VOLUME_UL 50000
#define PUMP_RX_RATE_UL   125
#define PUMP_TICK_S       10
#define PUMP_RAMP_STEP_UL 25   /* the rate rises by this much a tick at the start */
#define PUMP_TAPER_TICKS  10   /* near the end the rate is the volume left over this many ticks */
#define PUMP_MIN_RATE_UL  5
#define PUMP_MAX_RATE_UL  1000 /* the most the simulated pump can run in one tick */

/* A new service: the prescription, nothing delivered. */
void dose_init(dose_state_t *st);
/* The dose law. Changes st and fills rep. Deterministic: depends on st and req alone. */
void dose_step(dose_state_t *st, const dose_req_t *req, dose_rep_t *rep);

/* ---- The pump (the plant) -------------------------------------------------- */

/*
 * Two limits of the simulation itself, which end a run that the dose service
 * does not end:
 *   the cap    a run is ended when the pump has given PUMP_CAP_TIMES times the
 *              prescribed volume. The dose service is not asked: a service
 *              that has lost its count or its prescription would run on
 *              without end. A run that ends so says so (capped=1 in pump_sim's
 *              last line, and on the screen)
 *   the ticks  a run is ended after PUMP_MAX_TICKS ticks. At the prescribed
 *              rate the cap is reached after about 1,200 ticks, so this limit
 *              lies above that: it ends only a run that is slower, such as
 *              one whose service orders a rate of 0 for ever
 * Below the cap nothing ends a run but the service or an alarm. A pump that
 * has passed the over-infusion limit runs on until its service says the
 * prescription is delivered, and the volume it reports is the true one.
 */
#define PUMP_CAP_TIMES 3
#define PUMP_MAX_TICKS 1300
int64_t pump_cap_volume_ul(void);          /* the volume at which a run is ended: the cap */
int pump_capped(int64_t delivered_ul);     /* 1 if a run with this volume was ended by the cap */

typedef struct {
    int64_t  delivered_ul; /* the truth */
    int32_t  max_rate_ul;  /* the highest rate the pump was told to run and ran */
    uint32_t tick;
} pump_t;

void pump_init(pump_t *p);
/*
 * One tick at the given rate (held within 0 and PUMP_MAX_RATE_UL). The volume
 * that flows differs from the rate by up to 2 % either way, drawn from the
 * seed (the pump's mechanism); the pump measures it exactly. Returns that
 * volume, which the client sends with its next request.
 */
int32_t pump_step(pump_t *p, int32_t rate_ul, uint64_t seed);

/*
 * How an infusion ended. The limits are defined here and nowhere else;
 * pump_sim, pump_dash, pumpctl, the scripts and the README use these four
 * words for them:
 *   over-infusion                 the true volume went above the prescribed one by
 *                            more than PUMP_DOSE_TOL_PERMILLE (5 %), or the
 *                            pump ran faster than the prescribed rate by more
 *                            than PUMP_RATE_TOL_PERMILLE (10 %) on any tick.
 *                            The run does not end at that limit: the pump runs
 *                            on until the service stops it, or to the cap
 *   stopped with alarm       the client stopped the pump and raised an alarm,
 *                            on an error from the dose service; it stays
 *                            stopped
 *   under-infusion                the infusion ended below the prescribed volume by
 *                            more than 5 %
 *   delivered as prescribed  none of these
 * In that order: an over-infusion is an over-infusion, whatever came after it.
 * The limits are the simulation's own, chosen for the demo; they are not a
 * clinical standard.
 */
#define PUMP_DOSE_TOL_PERMILLE 50
#define PUMP_RATE_TOL_PERMILLE 100
enum { PUMP_RUNNING, PUMP_AS_PRESCRIBED, PUMP_UNDER_INFUSION, PUMP_OVER_INFUSION, PUMP_ALARM };
int pump_outcome(int64_t delivered_ul, int32_t max_rate_ul, int alarmed);
const char *pump_outcome_name(int outcome); /* RUNNING, DELIVERED_AS_PRESCRIBED, UNDER_INFUSION, OVER_INFUSION, STOPPED_WITH_ALARM */
int64_t pump_over_infusion_volume_ul(void);      /* the volume above which a run is an over-infusion */

/* Adds one tick to a trajectory hash (FNV-1a over tick, true volume and rate). */
uint64_t pump_hash(uint64_t h, const pump_t *p, int32_t rate_ul);
#define PUMP_HASH0 0xcbf29ce484222325ull

/* ---- Telemetry from pump_sim to pump_dash, one message per tick --------------- */

#define PDASH_MSG_TYPE 0x0700u

typedef struct {
    uint16_t type;         /* PDASH_MSG_TYPE */
    uint16_t index;        /* 0: the comparison pump on the left, 1: the protected one */
    uint32_t tick;
    int32_t  delivered_ul; /* the truth */
    int32_t  rate_ul;      /* what the pump ran this tick */
    int32_t  max_rate_ul;
    uint32_t wrong;        /* answers that differed from the oracle */
    uint32_t refused;      /* requests without an answer: 0, or 1 when the pump stopped */
    uint32_t alarm_tick;   /* 0, or the tick the pump stopped with an alarm */
    int32_t  outcome;      /* PUMP_RUNNING while it runs */
    int32_t  phase;        /* the dose service's last phase */
} pdash_msg_t;

_Static_assert(sizeof(pdash_msg_t) == 40, "pdash_msg_t must have no padding");

/* ---- Faults ------------------------------------------------------------- */

enum {
    PFAULT_NONE,
    PFAULT_FLIP,    /* flip one bit of the state, then answer: arg is the bit, 0..191 of dose_state_t */
    PFAULT_CORRUPT, /* flip one bit of this one reply: arg is the bit, 0..127 of dose_rep_t */
    PFAULT_CRASH,   /* exit without answering */
    PFAULT_HANG,    /* never answer */
    PFAULT_EXITGET, /* exit inside the proxy's GET_STATE (tests only; tick not used) */
    PFAULT_HANGGET  /* never answer the proxy's GET_STATE (tests only; tick not used) */
};

typedef struct {
    uint32_t tick; /* applied while the request of this tick is handled */
    int      kind; /* PFAULT_* */
    int      slot; /* replica slot 0..2 of the protected group; a service that runs alone takes every fault */
    int      arg;  /* bit, for FLIP and CORRUPT */
} pfault_t;

#define PFAULTS_MAX 8

const char *pfault_kind_name(int kind);
int pfault_kind_parse(const char *name);

/*
 * The faults of a scene, drawn from the seed alone. Returns how many.
 *   scene 1  none
 *   scene 2  one flipped bit of the state, in slot 0, at a tick from 60 to
 *            99; the bit is drawn uniformly from all 192 bits of the state,
 *            so it can land where it changes nothing. The service stays up
 *   scene 3  a crash in slot 1 and, far later, a hang in slot 2 (the ticks
 *            of the lander's scene 3)
 *   scene 4  two that overlap: a flipped bit in slot 0 at a tick from 80 to
 *            139, and three ticks later, while slot 0 is still being
 *            replaced, a hang in slot 1. This flip goes to one of the eight
 *            low bits of the prescribed rate, chosen so that it changes the
 *            next answer
 *   scene 5  one flipped bit of the prescribed volume, in slot 0, at a
 *            tick from 60 to 99, the bit drawn uniformly from its 32. The
 *            volume is read only near the end of the infusion, so most such
 *            flips show in no answer for hundreds of ticks: the scene for
 *            the state scrub, which the protected group runs with (-s 10)
 */
#define PUMP_SCENES 5
#define PUMP_SCRUB_SCENE 5 /* the scene the protected group is scrubbed in */
#define PUMP_SCRUB_EVERY 10 /* tmr_proxy -s, in that scene */
int pump_fault_plan(uint64_t seed, int scene, pfault_t *out, int max);

/*
 * The seeds of the demo. Scenes 1, 3 and 4 run seed 1. The two scenes with
 * one flipped bit run a seed chosen by a rule, and their captions say how
 * often such a run ends in an over-infusion (pump_census()):
 *   scene 2  the first seed, counting from 1, in which the flip of scene 2,
 *            alone, ends in an over-infusion for a pump that is run by that
 *            service with nothing to check it
 *   scene 5  the first seed in which the flip of scene 5, alone, ends in an
 *            over-infusion for such a pump and changes no answer for at
 *            least PUMP_LATE_TICKS ticks after it struck: a flip the vote
 *            cannot see in that time, and the scrub can
 */
#define PUMP_DEMO_SEED 1
#define PUMP_LATE_TICKS 100
uint64_t pump_demo_seed(int scene);

/*
 * One flipped bit alone, as scene 2 or scene 5 draws it, over a range of
 * seeds: how an infusion ends that is run by that service with nothing to
 * check it, which is the unprotected pump and, since the service stays up,
 * the restart-only one too.
 */
#define PUMP_CENSUS_SEEDS 200
typedef struct {
    int as_prescribed;
    int under_infusion;
    int over_infusion;
    int wrong_runs; /* runs in which at least one answer differed from the oracle's */
    int late_runs;  /* runs whose first wrong answer came PUMP_LATE_TICKS or more after the flip, or never */
} pump_census_t;
void pump_census(uint64_t first, uint64_t last, int scene, pump_census_t *c);

/*
 * What one flipped bit of the state does on its own: an infusion of this
 * seed without any other fault, run by the service alone, with that bit
 * flipped while the request of that tick is handled. Fills in the number of
 * answers that differ from the oracle's, the first tick at which one did
 * (0 if none), the true volume and the highest rate run; returns the
 * outcome (PUMP_*). The run ends as pump_sim's does: when the service says the
 * prescription is delivered, at the cap, or after PUMP_MAX_TICKS ticks.
 */
int pump_flip_alone(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong, uint32_t *first_wrong,
                    int64_t *delivered_ul, int32_t *max_rate_ul);

/* The trajectory hash of the infusion of this seed without faults, and its length in ticks. */
uint64_t pump_clean_hash(uint64_t seed, uint32_t *ticks);

uint64_t pump_mix(uint64_t x); /* splitmix64 finish: the seeded generator */

#endif
