/*
 * The lander demo: messages and models. PLAN.md section 2.10.
 *
 * Pure C11, no QNX headers: guidance_svc, lander_sim, faultctl and dash use
 * it on the target, and tests/host/test_models.c on the build host.
 *
 * A one-dimensional powered descent. All arithmetic is integer, so that
 * three replicas of the guidance, and the client's own copy of it (the
 * oracle), give the same answer to the bit.
 *
 * Units: millimetres, millimetres per second, throttle in tenths of a
 * percent (0 to 1000). One tick is 0.1 s of simulated time. Velocity is
 * negative while the lander descends.
 */
#ifndef TMR_LANDER_H
#define TMR_LANDER_H

#include <stdint.h>

/* ---- The guidance service's messages ---------------------------------- */

#define GUID_MSG_TYPE 0x0400u /* above _IO_MAX (0x1FF), and not the proxy's control type */
#define GUID_OP_STEP  1u

typedef struct {
    uint16_t type;     /* GUID_MSG_TYPE */
    uint16_t op;       /* GUID_OP_STEP */
    uint32_t tick;     /* 1, 2, 3, ... */
    int32_t  alt_mm;   /* measured altitude above the landing site */
    int32_t  vel_mmps; /* measured vertical velocity, negative going down */
} guid_req_t;

typedef struct {
    uint32_t tick;     /* the tick this answers */
    int32_t  throttle; /* 0 to 1000 */
    int32_t  phase;    /* GUID_PHASE_* */
    uint32_t zero;     /* 0 */
} guid_rep_t;

#define GUID_PHASE_BRAKING  0
#define GUID_PHASE_TERMINAL 1 /* below 30 m */

/* The state the service keeps from one request to the next; what the proxy copies to a new replica. */
typedef struct {
    uint32_t tick;  /* last tick answered, 0 before the first */
    int32_t  phase;
    int32_t  alt_f; /* filtered altitude, mm */
    int32_t  integ; /* integral of the velocity error, mm */
} guid_state_t;

_Static_assert(sizeof(guid_req_t) == 16, "guid_req_t must have no padding");
_Static_assert(sizeof(guid_rep_t) == 16, "guid_rep_t must have no padding");
_Static_assert(sizeof(guid_state_t) == 16, "guid_state_t must have no padding");

/* The guidance law. Changes st and fills rep. Deterministic: depends on st and req alone. */
void guid_step(guid_state_t *st, const guid_req_t *req, guid_rep_t *rep);

/* ---- The plant ---------------------------------------------------------- */

#define LANDER_G_MMPS2     1620  /* gravity */
#define LANDER_AMAX_MMPS2  6000  /* acceleration at full throttle */
#define LANDER_ALT0_MM     500000
#define LANDER_VEL0_MMPS   (-20000)
#define LANDER_FUEL0       400000 /* throttle units: a tick at throttle t uses t */
#define LANDER_SOFT_MMPS   2000  /* a touchdown at up to this speed is a soft landing */
#define LANDER_SAFE_MMPS   5000  /* a touchdown at up to this speed is survived: above the soft limit, a hard landing */
#define LANDER_MAX_TICKS   3000

typedef struct {
    int64_t  alt_mm;
    int64_t  vel_mmps;
    int64_t  fuel;
    uint32_t tick;
} lander_t;

/*
 * How a descent ended, by the speed at touchdown. The limits are defined
 * here and nowhere else; lander_sim, dash, faultctl, the scripts and the
 * README all use these three words for them:
 *   soft landing   at up to LANDER_SOFT_MMPS, 2 m/s
 *   hard landing   faster than that and at up to LANDER_SAFE_MMPS, 5 m/s:
 *                  the lander survives it
 *   crash          faster than 5 m/s
 * The guidance lands at about 0.8 m/s and the client's backup law at about
 * 2.9 m/s, so the first limit lies between the two: a landing on the backup
 * law is a hard landing.
 */
enum { LANDING_NONE, LANDING_SOFT, LANDING_HARD, LANDING_CRASHED };
int landing_class(int64_t touchdown_mmps);
const char *landing_name(int landing); /* NOT_DOWN, SOFT_LANDING, HARD_LANDING, CRASHED */

void lander_init(lander_t *l);
/* One tick of physics with the given throttle. Returns 1 when the lander has reached the ground. */
int lander_step(lander_t *l, int32_t throttle);
/* The sensor readings for this tick: the truth with a little noise drawn from the seed. */
void lander_measure(const lander_t *l, uint64_t seed, int32_t *alt_mm, int32_t *vel_mmps);
/* The backup law built into the client: simple, needs no state, lands harder. */
int32_t lander_backup_law(int32_t alt_mm, int32_t vel_mmps);
/*
 * What the client flies by: guidance's answer on every tick that guidance
 * answers, and the backup law on every tick that it does not (an error, a
 * refusal, no answer in time). A lander that has fallen back returns to
 * guidance as soon as guidance answers again, so that a service that is
 * only restarted gets its best chance. Counts the ticks that had no answer.
 */
typedef struct {
    int      on_backup;    /* the last tick was flown by the backup law */
    uint32_t backup_from;  /* the first tick without an answer, 0 if every tick was answered */
    uint32_t backup_since; /* the first tick of the stretch on the backup law that is going on, else 0 */
    uint32_t refused;      /* ticks without an answer, which are the ticks flown by the backup law */
    uint32_t returns;      /* times guidance answered again after a tick without an answer */
} client_t;
int32_t client_throttle(client_t *c, uint32_t tick, int answered, int32_t guided, int32_t alt_mm, int32_t vel_mmps);

/* Adds one tick to a trajectory hash (FNV-1a over tick, altitude, velocity and throttle). */
uint64_t lander_hash(uint64_t h, const lander_t *l, int32_t throttle);
#define LANDER_HASH0 0xcbf29ce484222325ull

/* ---- Telemetry from lander_sim to dash, one message per tick ------------- */

#define DASH_MSG_TYPE 0x0500u

#define OUTCOME_FLYING  0
#define OUTCOME_LANDED  1 /* touchdown at up to LANDER_SAFE_MMPS */
#define OUTCOME_CRASHED 2

typedef struct {
    uint16_t type;          /* DASH_MSG_TYPE */
    uint16_t index;         /* 0: the comparison lander on the left, 1: the protected one */
    uint32_t tick;
    int32_t  alt_mm;
    int32_t  vel_mmps;
    int32_t  throttle;      /* what the lander flew by this tick */
    int32_t  fuel_permille;
    uint32_t wrong;         /* answers that differed from the oracle */
    uint32_t refused;       /* ticks without an answer */
    uint32_t backup_from;   /* 0, or the first tick flown by the backup law */
    int32_t  outcome;       /* OUTCOME_* */
    int32_t  touchdown_mmps;
    uint32_t backup_since;  /* 0 while flying by guidance, else the tick this stretch on the backup law began */
} dash_msg_t;

_Static_assert(sizeof(dash_msg_t) == 48, "dash_msg_t must have no padding");

/* ---- Faults ------------------------------------------------------------- */

enum {
    FAULT_NONE,
    FAULT_FLIP,    /* flip one bit of the state, then answer: arg is the bit, 0..127 of guid_state_t */
    FAULT_CORRUPT, /* flip one bit of this one reply: arg is the bit, 0..127 of guid_rep_t */
    FAULT_CRASH,   /* exit without answering */
    FAULT_HANG,    /* never answer */
    FAULT_EXITGET, /* exit inside the proxy's GET_STATE (tests only; tick not used) */
    FAULT_HANGGET  /* never answer the proxy's GET_STATE (tests only; tick not used) */
};

typedef struct {
    uint32_t tick; /* applied while the request of this tick is handled */
    int      kind; /* FAULT_* */
    int      slot; /* replica slot 0..2 of the protected group; an unprotected service takes every fault */
    int      arg;  /* bit, for FLIP and CORRUPT */
} fault_t;

#define FAULTS_MAX 8

const char *fault_kind_name(int kind);
int fault_kind_parse(const char *name);

/*
 * The faults of a demo scene, drawn from the seed alone. Returns how many.
 *   scene 1  none
 *   scene 2  one flipped bit of the state, in slot 0; the service stays alive
 *   scene 3  a crash in slot 1 and, far later, a hang in slot 2
 *   scene 4  two that overlap: a flipped bit in slot 0, and three ticks
 *            later, while slot 0 is still being replaced, a hang in slot 1
 * The same seed gives the same faults at the same ticks, for every lander.
 */
#define DEMO_SCENES 4
int fault_plan(uint64_t seed, int scene, fault_t *out, int max);

/*
 * The seeds of the demo. Scenes 1, 3 and 4 fly seed 1, the first seed
 * there is. Scene 2, one flipped bit with the service alive, flies
 * DEMO_SCENE2_SEED: the first seed, counting from 1, in which a lander
 * that is flown by that guidance alone crashes before a descent without
 * faults would have ended. That seed is chosen, and the screen says how
 * often such a run ends in a crash (flip_census()).
 *
 * Why "before a descent without faults would have ended". The flips that
 * crash the lander are of two sorts. Most set a high bit of the integral
 * term: the guidance orders full thrust, the lander climbs for kilometres
 * until its fuel is gone, and comes down after about 2,400 ticks. That is
 * a crash like any other in the counts, and five times too long for a
 * scene. The others clear such a bit: the guidance cuts the thrust and
 * the lander falls from where it is. Seeds 2, 6 and 7 are of the first
 * sort, seed 8 is the first of the second (tests/host/test_models.c).
 */
#define DEMO_SEED 1
#define DEMO_SCENE2_SEED 8
uint64_t demo_seed(int scene);

/*
 * One flipped bit alone, over a range of seeds: how a lander ends that is
 * flown by that guidance with nothing to check it, which is the unprotected
 * lander and, since the service stays up, the restart-only one too. For each seed
 * the flip of scene 2 of that seed (tick 60 to 99, one of bits 16 to 23 of
 * the integral term); or, with any_bit, a flip at the same tick of a bit
 * drawn from all 128 bits of the state.
 */
#define DEMO_CENSUS_SEEDS 200
typedef struct {
    int soft;       /* soft landings */
    int hard;       /* hard landings */
    int crashed;
    int wrong_runs; /* runs in which at least one answer differed from the oracle's */
} census_t;
void flip_census(uint64_t first, uint64_t last, int any_bit, census_t *c);

/*
 * The faults of one run of the campaign (PLAN.md 7.4), drawn from the seed
 * alone; fault_plan() gives them for the scene number CAMPAIGN_SCENE.
 *   how many   1, 2 or 3
 *   kind       a flipped bit of the state, a flipped bit of one reply, a
 *              crash or a hang, each as likely as the others
 *   tick       20 to 419, no two faults of a run at the same tick; a
 *              descent without faults lasts about 500 ticks, so a late
 *              fault can come after the landing and strike nothing
 *   slot       0, 1 or 2, for the protected group
 *   bit        any of the 128 bits of the state, or of the reply: nothing
 *              is chosen, so a flip can land where it changes nothing
 * The plan comes back in the order of the ticks.
 */
#define CAMPAIGN_SCENE 9
#define CAMPAIGN_FAULTS_MAX 3
#define CAMPAIGN_TICK_MIN 20u
#define CAMPAIGN_TICK_SPAN 400u
int campaign_plan(uint64_t seed, fault_t *out, int max);

/*
 * What one flipped bit of the state does on its own: a descent of this seed
 * without any other fault, flown by the guidance alone (no backup law), with
 * that bit flipped while the request of that tick is handled. Fills in the
 * number of answers that differ from the oracle's, and returns OUTCOME_*.
 * A flip after which no answer differs is "harmless" in the campaign's
 * report; this is how the report knows, for every flip of every plan.
 */
int flip_alone(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong);
/* The same, and the speed at touchdown as well. */
int flip_alone_speed(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong, int64_t *touchdown_mmps);

/* The trajectory hash of the descent of this seed without faults. */
uint64_t clean_hash(uint64_t seed);

uint64_t demo_mix(uint64_t x); /* splitmix64 finish: the seeded generator */

#endif
