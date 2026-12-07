/*
 * Host unit test for the infusion pump simulation's models (demo/pump/pump_model.c). PLAN.md 6.8.
 *
 *   - without faults the dose law delivers the prescription, within its
 *     limits, for seeds 1 to 200; seed 1 gives the stored length and
 *     trajectory hash
 *   - the four outcomes and their limits, defined once in pump.h
 *   - the simulation's cap: a run is not ended at the over-infusion limit, it
 *     runs on until the service ends it, or to three times the prescription
 *   - a dose service that starts again from nothing in the middle of an
 *     infusion (what a restart without the state gives) delivers the whole
 *     prescription again: an over-infusion, at every tick it could happen
 *   - the fault plans of the four scenes: their shape for seeds 1 to 1,000;
 *     scene 2's bit is drawn from all 192 bits of the state
 *   - one flipped bit alone over seeds 1 to 200: the stored counts, which
 *     are what the demo's caption of scene 2 and the README say; and the
 *     seed of scene 2 is the first whose flip ends in an over-infusion
 *   - every flip of scene 4 changes the next answer
 */
#include "test.h"
#include "pump.h"

#include <inttypes.h>
#include <string.h>

/* Seed 1, without faults. Written down from the first run of this test. */
#define SEED1_TICKS 434u
#define SEED1_HASH  UINT64_C(0x7e3be862dea2fa8f)

/* One flipped bit alone, as scene 2 draws it, seeds 1 to 200 (pump_census()). */
#define CENSUS_AS_PRESCRIBED 125
#define CENSUS_UNDER_INFUSION     33
#define CENSUS_OVER_INFUSION      42
#define CENSUS_WRONG_RUNS    101
#define SCENE2_SEED          4u
/* The same for the flip of scene 5, a bit of the prescribed volume. */
#define CENSUS5_AS_PRESCRIBED 68
#define CENSUS5_UNDER         16
#define CENSUS5_OVER          116
#define SCENE5_SEED           1u

/* An infusion of this seed in which the service is replaced by a new one, with nothing delivered by its
 * count, while the request of tick restart_at is handled. Returns the outcome. */
static int restarted_at(uint64_t seed, uint32_t restart_at, int64_t *delivered_ul)
{
    dose_state_t st;
    pump_t p;
    int32_t flow = 0;

    dose_init(&st);
    pump_init(&p);
    while (p.tick < PUMP_MAX_TICKS) {
        dose_req_t rq = { DOSE_MSG_TYPE, DOSE_OP_STEP, p.tick + 1, flow, 0 };
        dose_rep_t rep;

        if (rq.tick == restart_at) {
            dose_init(&st);
        }
        dose_step(&st, &rq, &rep);
        if (rep.phase == DOSE_PHASE_DONE && rep.rate_ul == 0) {
            break;
        }
        flow = pump_step(&p, rep.rate_ul, seed);
        if (pump_capped(p.delivered_ul)) {
            break;
        }
    }
    if (delivered_ul != NULL) {
        *delivered_ul = p.delivered_ul;
    }
    return pump_outcome(p.delivered_ul, p.max_rate_ul, 0);
}

int main(void)
{
    uint32_t ticks;
    pump_census_t c;

    /* Without faults. */
    T_CHECK(pump_clean_hash(1, &ticks) == SEED1_HASH);
    T_CHECK(ticks == SEED1_TICKS);
    for (uint64_t seed = 1; seed <= 200; seed++) {
        uint32_t wrong, first;
        int64_t vol;
        int32_t mr;

        snprintf(t_context, sizeof t_context, "seed %" PRIu64 " without faults", seed);
        /* A flip of bit 0 of the tick field at tick 1 changes nothing: the tick is written anew. */
        T_CHECK(pump_flip_alone(seed, 1, 0, &wrong, &first, &vol, &mr) == PUMP_AS_PRESCRIBED);
        T_CHECK(wrong == 0 && first == 0);
        T_CHECK(mr == PUMP_RX_RATE_UL);
        T_CHECK(vol * 1000 >= (int64_t)PUMP_RX_VOLUME_UL * 999 && vol * 1000 <= (int64_t)PUMP_RX_VOLUME_UL * 1001);
        (void)pump_clean_hash(seed, &ticks);
        T_CHECK(ticks > 400 && ticks < 470);
    }
    t_context[0] = '\0';

    /* The four outcomes, by the limits of pump.h. */
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL, PUMP_RX_RATE_UL, 0) == PUMP_AS_PRESCRIBED);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL * 105 / 100, PUMP_RX_RATE_UL, 0) == PUMP_AS_PRESCRIBED);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL * 105 / 100 + 1, PUMP_RX_RATE_UL, 0) == PUMP_OVER_INFUSION);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL * 95 / 100, PUMP_RX_RATE_UL, 0) == PUMP_AS_PRESCRIBED);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL * 95 / 100 - 1, PUMP_RX_RATE_UL, 0) == PUMP_UNDER_INFUSION);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL, PUMP_RX_RATE_UL * 110 / 100, 0) == PUMP_AS_PRESCRIBED);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL, PUMP_RX_RATE_UL * 110 / 100 + 1, 0) == PUMP_OVER_INFUSION);
    T_CHECK(pump_outcome(1000, PUMP_RX_RATE_UL, 1) == PUMP_ALARM);
    T_CHECK(pump_outcome(PUMP_RX_VOLUME_UL * 2, PUMP_RX_RATE_UL, 1) == PUMP_OVER_INFUSION);
    T_CHECK(pump_outcome(1000, PUMP_RX_RATE_UL * 2, 1) == PUMP_OVER_INFUSION);
    T_CHECK(strcmp(pump_outcome_name(PUMP_AS_PRESCRIBED), "DELIVERED_AS_PRESCRIBED") == 0);
    T_CHECK(strcmp(pump_outcome_name(PUMP_ALARM), "STOPPED_WITH_ALARM") == 0);

    /* A service that starts again from nothing delivers the whole prescription again. */
    for (uint32_t at = 2; at < SEED1_TICKS; at++) {
        snprintf(t_context, sizeof t_context, "service started again at tick %u", at);
        /* Before the first 5 % has been given, starting again is not yet an over-infusion by the limits. */
        if (at > 25) {
            int64_t vol;

            T_CHECK(restarted_at(1, at, &vol) == PUMP_OVER_INFUSION);
            /* The run is not ended at the over-infusion limit: the new service delivers its whole
             * prescription on top of what the pump had given, which is less than twice the prescription. */
            T_CHECK(vol > PUMP_RX_VOLUME_UL + 2500 && vol < 2 * (int64_t)PUMP_RX_VOLUME_UL + 500 && !pump_capped(vol));
        }
    }
    t_context[0] = '\0';

    /* The cap: three times the prescription, and reachable before the tick limit at the prescribed rate. */
    T_CHECK(pump_cap_volume_ul() == 3 * (int64_t)PUMP_RX_VOLUME_UL);
    T_CHECK(!pump_capped(pump_cap_volume_ul() - 1) && pump_capped(pump_cap_volume_ul()));
    T_CHECK(pump_cap_volume_ul() > pump_over_infusion_volume_ul());
    T_CHECK((int64_t)PUMP_MAX_TICKS * PUMP_RX_RATE_UL * 98 / 100 > pump_cap_volume_ul());
    {
        /* One flipped bit alone, as scenes 2 and 5 draw it, seeds 1 to 200: how far the runs go. */
        int capped[2] = { 0, 0 }, past[2] = { 0, 0 };

        for (int k = 0; k < 2; k++) {
            for (uint64_t seed = 1; seed <= PUMP_CENSUS_SEEDS; seed++) {
                pfault_t plan[PFAULTS_MAX];
                uint32_t wrong, first;
                int64_t vol;
                int32_t mr;
                int o;

                snprintf(t_context, sizeof t_context, "the flip of scene %d, seed %" PRIu64, k == 0 ? 2 : 5, seed);
                (void)pump_fault_plan(seed, k == 0 ? 2 : 5, plan, PFAULTS_MAX);
                o = pump_flip_alone(seed, plan[0].tick, plan[0].arg, &wrong, &first, &vol, &mr);
                /* No run goes past the cap by more than one tick at the highest rate. */
                T_CHECK(vol < pump_cap_volume_ul() + PUMP_MAX_RATE_UL * 102 / 100);
                if (pump_capped(vol)) {
                    capped[k]++;
                    T_CHECK(o == PUMP_OVER_INFUSION && wrong > 0);
                } else if (vol > pump_over_infusion_volume_ul()) {
                    past[k]++; /* past the over-infusion limit, and ended by the service below the cap */
                    T_CHECK(o == PUMP_OVER_INFUSION && wrong > 0);
                }
            }
        }
        t_context[0] = '\0';
        printf("the cap: scene 2's flip, seeds 1..200: %d runs ended by the cap, %d past the over-infusion limit and "
               "ended by the service; scene 5's flip: %d and %d\n", capped[0], past[0], capped[1], past[1]);
        T_CHECK(capped[0] > 0 && capped[1] > 0 && past[1] > 0);
    }

    /* The fault plans. */
    for (uint64_t seed = 1; seed <= 1000; seed++) {
        pfault_t plan[PFAULTS_MAX];
        int n;

        snprintf(t_context, sizeof t_context, "plans of seed %" PRIu64, seed);
        T_CHECK(pump_fault_plan(seed, 1, plan, PFAULTS_MAX) == 0);
        n = pump_fault_plan(seed, 2, plan, PFAULTS_MAX);
        T_CHECK(n == 1 && plan[0].kind == PFAULT_FLIP && plan[0].slot == 0);
        T_CHECK(plan[0].tick >= 60 && plan[0].tick <= 99 && plan[0].arg >= 0 && plan[0].arg < DOSE_STATE_BITS);
        n = pump_fault_plan(seed, 3, plan, PFAULTS_MAX);
        T_CHECK(n == 2 && plan[0].kind == PFAULT_CRASH && plan[0].slot == 1 && plan[1].kind == PFAULT_HANG
                && plan[1].slot == 2 && plan[1].tick >= plan[0].tick + 90 && plan[1].tick < SEED1_TICKS - 20);
        n = pump_fault_plan(seed, 4, plan, PFAULTS_MAX);
        T_CHECK(n == 2 && plan[0].kind == PFAULT_FLIP && plan[0].slot == 0 && plan[0].arg >= 96 && plan[0].arg < 104
                && plan[1].kind == PFAULT_HANG && plan[1].slot == 1 && plan[1].tick == plan[0].tick + 3);
        if (seed <= 200) {
            uint32_t wrong, first;
            int64_t vol;
            int32_t mr;

            /* Scene 4's flip changes the answer of its own tick. */
            (void)pump_flip_alone(seed, plan[0].tick, plan[0].arg, &wrong, &first, &vol, &mr);
            T_CHECK(first == plan[0].tick);
        }
    }
    t_context[0] = '\0';
    {
        /* Scene 2's bit is drawn from the whole state: every one of the six words is hit in 1,000 seeds. */
        int words[6] = { 0 };
        int all = 1;

        for (uint64_t seed = 1; seed <= 1000; seed++) {
            pfault_t plan[PFAULTS_MAX];

            (void)pump_fault_plan(seed, 2, plan, PFAULTS_MAX);
            words[plan[0].arg / 32]++;
        }
        for (int i = 0; i < 6; i++) {
            all &= words[i] > 100;
        }
        T_CHECK(all);
    }

    /* One flipped bit alone, seeds 1 to 200: the counts the caption and the README give. */
    pump_census(1, PUMP_CENSUS_SEEDS, 2, &c);
    T_CHECK(c.as_prescribed == CENSUS_AS_PRESCRIBED);
    T_CHECK(c.under_infusion == CENSUS_UNDER_INFUSION);
    T_CHECK(c.over_infusion == CENSUS_OVER_INFUSION);
    T_CHECK(c.wrong_runs == CENSUS_WRONG_RUNS);
    T_CHECK(c.as_prescribed + c.under_infusion + c.over_infusion == PUMP_CENSUS_SEEDS);
    printf("census: seeds 1..200 as_prescribed=%d under_infusion=%d over_infusion=%d wrong_runs=%d\n", c.as_prescribed,
           c.under_infusion, c.over_infusion, c.wrong_runs);

    /* Scene 2's seed: the first whose flip ends in an over-infusion. */
    T_CHECK(pump_demo_seed(2) == SCENE2_SEED);
    T_CHECK(pump_demo_seed(1) == 1 && pump_demo_seed(3) == 1 && pump_demo_seed(4) == 1);

    /* Scene 5: the census, and its seed is the first whose flip over-infuses and shows in no answer for
     * PUMP_LATE_TICKS ticks. */
    pump_census(1, PUMP_CENSUS_SEEDS, 5, &c);
    T_CHECK(c.as_prescribed == CENSUS5_AS_PRESCRIBED);
    T_CHECK(c.under_infusion == CENSUS5_UNDER);
    T_CHECK(c.over_infusion == CENSUS5_OVER);
    printf("census: scene 5, seeds 1..200 as_prescribed=%d under_infusion=%d over_infusion=%d wrong_runs=%d late_runs=%d\n",
           c.as_prescribed, c.under_infusion, c.over_infusion, c.wrong_runs, c.late_runs);
    T_CHECK(pump_demo_seed(5) == SCENE5_SEED);
    {
        pfault_t plan[PFAULTS_MAX];
        uint32_t wrong, first;
        int64_t vol;
        int32_t mr;

        (void)pump_fault_plan(SCENE5_SEED, 5, plan, PFAULTS_MAX);
        T_CHECK(pump_flip_alone(SCENE5_SEED, plan[0].tick, plan[0].arg, &wrong, &first, &vol, &mr) == PUMP_OVER_INFUSION);
        T_CHECK(first >= plan[0].tick + PUMP_LATE_TICKS);
        /* The demo's run of scene 5: bit 16 of the prescribed volume is set, the service delivers 65,536 uL
         * more than was prescribed and then says it is done. The run is not capped, and that is the amount
         * the screen shows. */
        T_CHECK(plan[0].arg == 64 + 16);
        T_CHECK(vol >= PUMP_RX_VOLUME_UL + 65536 && vol < PUMP_RX_VOLUME_UL + 65536 + PUMP_MIN_RATE_UL * 2);
        T_CHECK(!pump_capped(vol));
        /* A scrub every PUMP_SCRUB_EVERY requests comes long before that. */
        T_CHECK(plan[0].tick + PUMP_SCRUB_EVERY < first);
    }
    for (uint64_t seed = 1; seed <= 1000; seed++) {
        pfault_t plan[PFAULTS_MAX];

        snprintf(t_context, sizeof t_context, "scene 5 plan of seed %" PRIu64, seed);
        T_CHECK(pump_fault_plan(seed, 5, plan, PFAULTS_MAX) == 1 && plan[0].kind == PFAULT_FLIP && plan[0].slot == 0
                && plan[0].tick >= 60 && plan[0].tick <= 99 && plan[0].arg >= 64 && plan[0].arg < 96);
    }
    t_context[0] = '\0';
    for (uint64_t seed = 1; seed <= SCENE2_SEED; seed++) {
        pfault_t plan[PFAULTS_MAX];
        uint32_t wrong, first;
        int64_t vol;
        int32_t mr;
        int o;

        (void)pump_fault_plan(seed, 2, plan, PFAULTS_MAX);
        o = pump_flip_alone(seed, plan[0].tick, plan[0].arg, &wrong, &first, &vol, &mr);
        T_CHECK((o == PUMP_OVER_INFUSION) == (seed == SCENE2_SEED));
    }

    return t_report("test_pump");
}
