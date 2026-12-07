/*
 * Host unit test for the lander demo's models (demo/lander/lander_model.c).
 * PLAN.md 7.1: the fault-free run reproduces a stored trajectory hash, the
 * seeded generator reproduces stored values, and the client's fallback
 * behaves as 2.10 says.
 *
 *   - the guidance law lands the lander, for seeds 1 to 50, and seed 1
 *     gives the stored trajectory hash and touchdown
 *   - the backup law lands survivably whenever it takes over, at every
 *     tick of the fault-free descent of seeds 1 to 5
 *   - a guidance whose state has one bit flipped in bits 20 to 23 of the
 *     integral crashes a lander that flies by it alone; the oracle sees a
 *     wrong answer at the tick of the flip
 *   - the client's fallback: a tick without an answer is flown by the
 *     backup law, and the client returns to guidance on the first tick that
 *     is answered again; a lander that loses guidance for any stretch of
 *     ticks and gets the same guidance back lands
 *   - the fault plans of the four scenes: stored values for seed 1, and
 *     their shape for seeds 1 to 1,000
 *   - the campaign's plans (PLAN.md 7.4): one to three faults from the seed
 *     alone, at different ticks, in order, of every kind, in every slot and
 *     on any bit; and what a flip does on its own, which is how the
 *     campaign's report tells a harmless flip from a harmful one
 *   - how a descent ended: the two limits of lander.h, with the guidance's
 *     landings below the first and the backup law's between the two
 *   - one flipped bit alone over seeds 1 to 200: the stored counts of soft
 *     landings, hard landings and crashes, which are what the demo's
 *     caption of scene 2 and the README say; and the seed of scene 2 is the
 *     first whose flip crashes the lander
 *   - the guidance state, request and reply have no padding: three replicas
 *     that hold the same state answer the same bytes
 */
#include "test.h"
#include "lander.h"

#include <string.h>

/* Seed 1, fault-free, guidance throughout. Written down from the first run of this test. */
#define SEED1_TICKS 499u
#define SEED1_HASH  UINT64_C(0x63c3c4ec43619df7)
#define SEED1_TOUCHDOWN_MMPS 766

/* One flipped bit alone over seeds 1 to 200 (flip_census()). Written down from the first run of this test;
 * the demo's caption of scene 2 takes its number from the same function, and the README states these. */
#define CENSUS_SOFT    90
#define CENSUS_HARD    3
#define CENSUS_CRASHED 107
#define ANY_SOFT       184
#define ANY_HARD       0
#define ANY_CRASHED    16
#define ANY_WRONG_RUNS 88

typedef struct {
    uint32_t ticks;
    int64_t  touchdown; /* mm/s, positive */
    uint64_t hash;
    int      wrong;     /* answers that differed from the oracle */
} flight_t;

/*
 * Flies one descent. If flip_tick is not 0, one bit of the guidance state is flipped while that tick is
 * handled (before the answer). If backup_tick is not 0, the client gets no answer from that tick on, or,
 * if back_tick is not 0, from that tick until the tick before back_tick; the guidance does not see the
 * requests of those ticks, as a service that is down does not.
 */
static uint32_t back_tick;

static flight_t fly(uint64_t seed, uint32_t flip_tick, int bit, uint32_t backup_tick)
{
    lander_t l;
    guid_state_t st = { 0 };
    guid_state_t oracle = { 0 };
    client_t c = { 0 };
    flight_t f = { 0, 0, LANDER_HASH0, 0 };
    int down = 0;

    lander_init(&l);
    while (!down && l.tick < LANDER_MAX_TICKS) {
        guid_req_t rq = { GUID_MSG_TYPE, GUID_OP_STEP, l.tick + 1, 0, 0 };
        guid_rep_t rep;
        guid_rep_t want;
        int32_t thr;

        lander_measure(&l, seed, &rq.alt_mm, &rq.vel_mmps);
        if (flip_tick != 0 && rq.tick == flip_tick) {
            uint32_t w[4];

            memcpy(w, &st, sizeof w);
            w[bit / 32] ^= 1u << (bit % 32);
            memcpy(&st, w, sizeof w);
        }
        int answered = backup_tick == 0 || rq.tick < backup_tick || (back_tick != 0 && rq.tick >= back_tick);

        memset(&rep, 0, sizeof rep);
        guid_step(&oracle, &rq, &want);
        if (answered || back_tick == 0) {
            guid_step(&st, &rq, &rep);
            f.wrong += memcmp(&rep, &want, sizeof rep) != 0;
        }
        thr = client_throttle(&c, rq.tick, answered, rep.throttle, rq.alt_mm, rq.vel_mmps);
        down = lander_step(&l, thr);
        f.hash = lander_hash(f.hash, &l, thr);
    }
    f.ticks = l.tick;
    f.touchdown = down ? -l.vel_mmps : -1;
    return f;
}

static int landed(const flight_t *f)
{
    return f->touchdown >= 0 && f->touchdown <= LANDER_SAFE_MMPS;
}

int main(void)
{
    flight_t f;

    /* The guidance law lands; seed 1 is what was written down. */
    for (uint64_t seed = 1; seed <= 50; seed++) {
        snprintf(t_context, sizeof t_context, "fault-free, seed %llu", (unsigned long long)seed);
        f = fly(seed, 0, 0, 0);
        T_CHECK(landed(&f));
        T_CHECK(f.touchdown <= 1000);
        T_CHECK(f.wrong == 0);
        if (seed == 1) {
            printf("seed 1: ticks=%u touchdown=%lld mm/s hash=%016llx\n", f.ticks, (long long)f.touchdown,
                   (unsigned long long)f.hash);
            T_CHECK(f.ticks == SEED1_TICKS);
            T_CHECK(f.hash == SEED1_HASH);
            T_CHECK(f.touchdown == SEED1_TOUCHDOWN_MMPS);
        }
        T_CHECK(fly(seed, 0, 0, 0).hash == f.hash);
    }

    /* The backup law lands survivably whenever it takes over, and harder than the guidance law. */
    for (uint64_t seed = 1; seed <= 5; seed++) {
        flight_t clean = fly(seed, 0, 0, 0);

        for (uint32_t t = 1; t <= clean.ticks; t++) {
            snprintf(t_context, sizeof t_context, "backup from tick %u, seed %llu", t, (unsigned long long)seed);
            f = fly(seed, 0, 0, t);
            T_CHECK(landed(&f));
            T_CHECK(f.touchdown > clean.touchdown);
        }
    }

    /* A flip of bits 20 to 23 of the integral, at ticks 60 to 140: wrong answers from that tick, and a crash. */
    for (uint64_t seed = 1; seed <= 5; seed++) {
        for (uint32_t t = 60; t <= 140; t += 5) {
            for (int bit = 116; bit <= 119; bit++) {
                snprintf(t_context, sizeof t_context, "flip of bit %d at tick %u, seed %llu", bit, t,
                         (unsigned long long)seed);
                f = fly(seed, t, bit, 0);
                T_CHECK(!landed(&f));
                T_CHECK(f.wrong > 0);
                /* The same flip, and the client switches to the backup law 3 ticks later: it lands. */
                f = fly(seed, t, bit, t + 3);
                T_CHECK(landed(&f));
            }
        }
    }

    /* The client's fallback. */
    t_context[0] = '\0';
    {
        client_t c = { 0 };

        T_CHECK(client_throttle(&c, 1, 1, 777, 400000, -20000) == 777);
        T_CHECK(c.on_backup == 0 && c.refused == 0);
        T_CHECK(client_throttle(&c, 2, 0, 777, 400000, -20000) == lander_backup_law(400000, -20000));
        T_CHECK(c.on_backup == 1 && c.backup_from == 2 && c.backup_since == 2 && c.refused == 1 && c.returns == 0);
        T_CHECK(client_throttle(&c, 3, 0, 777, 350000, -15000) == lander_backup_law(350000, -15000));
        T_CHECK(c.on_backup == 1 && c.backup_from == 2 && c.backup_since == 2 && c.refused == 2);
        /* Guidance answers again: the client flies by it again, at once. */
        T_CHECK(client_throttle(&c, 4, 1, 555, 300000, -10000) == 555);
        T_CHECK(c.on_backup == 0 && c.backup_from == 2 && c.backup_since == 0 && c.refused == 2 && c.returns == 1);
        T_CHECK(client_throttle(&c, 5, 1, 444, 300000, -10000) == 444);
        T_CHECK(c.returns == 1);
        /* And falls back again; the first tick without an answer stays the first. */
        T_CHECK(client_throttle(&c, 6, 0, 777, 300000, -10000) == lander_backup_law(300000, -10000));
        T_CHECK(c.on_backup == 1 && c.backup_from == 2 && c.backup_since == 6 && c.refused == 3 && c.returns == 1);
    }

    /*
     * Guidance is away for a stretch of ticks and comes back as it was (what a client of the proxy would
     * see if the proxy answered late): the lander lands, from every start and for gaps of 1 to 40 ticks.
     */
    for (uint64_t seed = 1; seed <= 3; seed++) {
        flight_t clean = fly(seed, 0, 0, 0);

        for (uint32_t t = 1; t + 41 <= clean.ticks; t += 7) {
            for (uint32_t gap = 1; gap <= 40; gap += 13) {
                snprintf(t_context, sizeof t_context, "no answer at ticks %u to %u, seed %llu", t, t + gap - 1,
                         (unsigned long long)seed);
                back_tick = t + gap;
                f = fly(seed, 0, 0, t);
                back_tick = 0;
                T_CHECK(landed(&f));
            }
        }
    }

    /* The fault plans: the same seed gives the same plan; stored values for seed 1. */
    {
        fault_t a[FAULTS_MAX];
        fault_t b[FAULTS_MAX];

        T_CHECK(fault_plan(1, 1, a, FAULTS_MAX) == 0);
        T_CHECK(fault_plan(1, 2, a, FAULTS_MAX) == 1);
        printf("seed 1 scene 2: %s@%u slot %d bit %d\n", fault_kind_name(a[0].kind), a[0].tick, a[0].slot, a[0].arg);
        T_CHECK(a[0].kind == FAULT_FLIP && a[0].tick == 83 && a[0].slot == 0 && a[0].arg == 112);
        T_CHECK(fault_plan(1, 3, a, FAULTS_MAX) == 2);
        printf("seed 1 scene 3: %s@%u slot %d, %s@%u slot %d\n", fault_kind_name(a[0].kind), a[0].tick, a[0].slot,
               fault_kind_name(a[1].kind), a[1].tick, a[1].slot);
        T_CHECK(a[0].kind == FAULT_CRASH && a[0].tick == 190 && a[1].kind == FAULT_HANG && a[1].tick == 299);
        T_CHECK(fault_plan(1, 4, b, FAULTS_MAX) == 2);
        printf("seed 1 scene 4: %s@%u slot %d bit %d, %s@%u slot %d\n", fault_kind_name(b[0].kind), b[0].tick,
               b[0].slot, b[0].arg, fault_kind_name(b[1].kind), b[1].tick, b[1].slot);
        T_CHECK(b[0].kind == FAULT_FLIP && b[0].tick == 123 && b[1].kind == FAULT_HANG && b[1].tick == 126);
        T_CHECK(fault_plan(1, DEMO_SCENES + 1, b, FAULTS_MAX) == 0);
        T_CHECK(demo_mix(0) == UINT64_C(0xe220a8397b1dcdaf));
        for (uint64_t seed = 1; seed <= 1000; seed++) {
            snprintf(t_context, sizeof t_context, "plan of seed %llu", (unsigned long long)seed);
            T_CHECK(fault_plan(seed, 2, a, FAULTS_MAX) == 1);
            T_CHECK(fault_plan(seed, 2, b, FAULTS_MAX) == 1 && memcmp(a, b, sizeof(fault_t)) == 0);
            T_CHECK(a[0].kind == FAULT_FLIP && a[0].slot == 0 && a[0].arg >= 112 && a[0].arg <= 119);
            T_CHECK(a[0].tick >= 60 && a[0].tick < 100);
            T_CHECK(fault_plan(seed, 3, a, FAULTS_MAX) == 2);
            T_CHECK(a[0].kind == FAULT_CRASH && a[0].slot == 1);
            T_CHECK(a[1].kind == FAULT_HANG && a[1].slot == 2);
            T_CHECK(a[0].tick >= 150 && a[1].tick >= a[0].tick + 90);
            T_CHECK(a[1].tick < 450);
            T_CHECK(fault_plan(seed, 4, a, FAULTS_MAX) == 2);
            T_CHECK(a[0].kind == FAULT_FLIP && a[0].slot == 0 && a[1].kind == FAULT_HANG && a[1].slot == 1);
            T_CHECK(a[1].tick == a[0].tick + 3 && a[0].tick >= 80 && a[0].tick < 140);
        }
        T_CHECK(fault_kind_parse("hang") == FAULT_HANG && fault_kind_parse("x") == FAULT_NONE);
        T_CHECK(strcmp(fault_kind_name(FAULT_EXITGET), "exitget") == 0);
    }

    /* The campaign's plans. */
    {
        fault_t a[FAULTS_MAX];
        fault_t b[FAULTS_MAX];
        unsigned by_count[CAMPAIGN_FAULTS_MAX + 1] = { 0 };
        unsigned by_kind[8] = { 0 };
        unsigned by_slot[3] = { 0 };
        unsigned char bit_seen[128] = { 0 };
        unsigned bits = 0;
        unsigned flips = 0;
        unsigned harmless = 0;
        int n;

        n = campaign_plan(1, a, FAULTS_MAX);
        printf("seed 1 campaign: %d fault(s):", n);
        for (int i = 0; i < n; i++) {
            printf(" %s@%u slot %d bit %d;", fault_kind_name(a[i].kind), a[i].tick, a[i].slot, a[i].arg);
        }
        printf("\n");
        for (uint64_t seed = 1; seed <= 1000; seed++) {
            snprintf(t_context, sizeof t_context, "campaign plan of seed %llu", (unsigned long long)seed);
            n = campaign_plan(seed, a, FAULTS_MAX);
            T_CHECK(n >= 1 && n <= CAMPAIGN_FAULTS_MAX);
            T_CHECK(campaign_plan(seed, b, FAULTS_MAX) == n && memcmp(a, b, sizeof(fault_t) * (size_t)n) == 0);
            T_CHECK(fault_plan(seed, CAMPAIGN_SCENE, b, FAULTS_MAX) == n && memcmp(a, b, sizeof(fault_t) * (size_t)n) == 0);
            by_count[n]++;
            for (int i = 0; i < n; i++) {
                T_CHECK(a[i].kind == FAULT_FLIP || a[i].kind == FAULT_CORRUPT || a[i].kind == FAULT_CRASH
                        || a[i].kind == FAULT_HANG);
                T_CHECK(a[i].slot >= 0 && a[i].slot <= 2);
                T_CHECK(a[i].tick >= CAMPAIGN_TICK_MIN && a[i].tick < CAMPAIGN_TICK_MIN + CAMPAIGN_TICK_SPAN + CAMPAIGN_FAULTS_MAX);
                T_CHECK(i == 0 || a[i].tick > a[i - 1].tick);
                T_CHECK(a[i].arg >= 0 && a[i].arg <= 127);
                by_kind[a[i].kind]++;
                by_slot[a[i].slot]++;
                if (a[i].kind == FAULT_FLIP) {
                    uint32_t wrong;

                    flips++;
                    if (!bit_seen[a[i].arg]) {
                        bit_seen[a[i].arg] = 1;
                        bits++;
                    }
                    (void)flip_alone(seed, a[i].tick, a[i].arg, &wrong);
                    harmless += wrong == 0;
                } else if (a[i].kind == FAULT_CRASH || a[i].kind == FAULT_HANG) {
                    T_CHECK(a[i].arg == 0);
                }
            }
        }
        t_context[0] = '\0';
        printf("campaign plans of seeds 1 to 1000: %u with one fault, %u with two, %u with three; %u flips, %u corrupt, "
               "%u crashes, %u hangs; slots %u %u %u; the flips went to %u different bits, and %u of the %u change "
               "no answer on their own\n", by_count[1], by_count[2], by_count[3], by_kind[FAULT_FLIP],
               by_kind[FAULT_CORRUPT], by_kind[FAULT_CRASH], by_kind[FAULT_HANG], by_slot[0], by_slot[1], by_slot[2],
               bits, harmless, flips);
        /* Nothing is chosen: every count, kind and slot comes up often, and the flips reach most bits. */
        for (int k = 1; k <= CAMPAIGN_FAULTS_MAX; k++) {
            T_CHECK(by_count[k] > 250);
        }
        T_CHECK(by_kind[FAULT_FLIP] > 350 && by_kind[FAULT_CORRUPT] > 350 && by_kind[FAULT_CRASH] > 350
                && by_kind[FAULT_HANG] > 350);
        T_CHECK(by_slot[0] > 500 && by_slot[1] > 500 && by_slot[2] > 500);
        T_CHECK(bits > 110);
        T_CHECK(harmless > 0 && harmless < flips);
    }

    /* What a flip does on its own. */
    {
        uint32_t wrong;

        T_CHECK(clean_hash(1) == SEED1_HASH);
        for (uint64_t seed = 1; seed <= 3; seed++) {
            for (uint32_t t = 30; t <= 300; t += 90) {
                for (int bit = 0; bit < 128; bit += 3) {
                    snprintf(t_context, sizeof t_context, "flip of bit %d alone at tick %u, seed %llu", bit, t,
                             (unsigned long long)seed);
                    f = fly(seed, t, bit, 0);
                    T_CHECK(flip_alone(seed, t, bit, &wrong) == (landed(&f) ? OUTCOME_LANDED : f.touchdown < 0
                            ? OUTCOME_FLYING : OUTCOME_CRASHED));
                    T_CHECK(wrong == (uint32_t)f.wrong);
                    /* A flip that changes no answer leaves the trajectory as it was. */
                    T_CHECK(wrong != 0 || f.hash == clean_hash(seed));
                }
            }
        }
        /* The last tick answered, the first word of the state, is written again by every request: a flip
         * there is gone with the next answer, and changes none. */
        t_context[0] = '\0';
        T_CHECK(flip_alone(1, 100, 20, &wrong) == OUTCOME_LANDED && wrong == 0);
        /* A high bit of the integral term is not. */
        T_CHECK(flip_alone(1, 100, 119, &wrong) == OUTCOME_CRASHED && wrong > 0);
    }

    /* How a descent ended. The limits are in lander.h, and nowhere else. */
    {
        t_context[0] = '\0';
        T_CHECK(LANDER_SOFT_MMPS == 2000 && LANDER_SAFE_MMPS == 5000);
        T_CHECK(landing_class(0) == LANDING_SOFT && landing_class(LANDER_SOFT_MMPS) == LANDING_SOFT);
        T_CHECK(landing_class(LANDER_SOFT_MMPS + 1) == LANDING_HARD && landing_class(LANDER_SAFE_MMPS) == LANDING_HARD);
        T_CHECK(landing_class(LANDER_SAFE_MMPS + 1) == LANDING_CRASHED);
        T_CHECK(strcmp(landing_name(LANDING_SOFT), "SOFT_LANDING") == 0);
        T_CHECK(strcmp(landing_name(LANDING_HARD), "HARD_LANDING") == 0);
        T_CHECK(strcmp(landing_name(LANDING_CRASHED), "CRASHED") == 0);
        T_CHECK(strcmp(landing_name(LANDING_NONE), "NOT_DOWN") == 0);
        /* The first limit lies between the guidance's landings and the backup law's, for every seed of the
         * census: a descent on guidance ends in a soft landing, and one that loses guidance for good at
         * any of these ticks ends in a hard one. */
        for (uint64_t seed = 1; seed <= DEMO_CENSUS_SEEDS; seed++) {
            snprintf(t_context, sizeof t_context, "landing limits, seed %llu", (unsigned long long)seed);
            f = fly(seed, 0, 0, 0);
            T_CHECK(landing_class(f.touchdown) == LANDING_SOFT);
            for (uint32_t t = 1; t <= 451; t += 150) {
                f = fly(seed, 0, 0, t);
                T_CHECK(f.touchdown >= 0 && landing_class(f.touchdown) == LANDING_HARD);
            }
        }
    }

    /* One flipped bit alone, seeds 1 to 200: what the caption of scene 2 and the README say. */
    {
        census_t c;
        census_t one;
        fault_t a[FAULTS_MAX];

        t_context[0] = '\0';
        flip_census(1, DEMO_CENSUS_SEEDS, 0, &c);
        printf("one flipped bit as scene 2 draws it, seeds 1 to %d: %d soft landings, %d hard landings, %d crashes; "
               "a wrong answer in %d runs\n", DEMO_CENSUS_SEEDS, c.soft, c.hard, c.crashed, c.wrong_runs);
        T_CHECK(c.soft + c.hard + c.crashed == DEMO_CENSUS_SEEDS);
        T_CHECK(c.soft == CENSUS_SOFT && c.hard == CENSUS_HARD && c.crashed == CENSUS_CRASHED);
        T_CHECK(c.wrong_runs == DEMO_CENSUS_SEEDS); /* a flip of those bits always changes an answer */
        flip_census(1, DEMO_CENSUS_SEEDS, 1, &c);
        printf("one flipped bit drawn from all 128 of the state, seeds 1 to %d: %d soft landings, %d hard landings, "
               "%d crashes; a wrong answer in %d runs\n", DEMO_CENSUS_SEEDS, c.soft, c.hard, c.crashed, c.wrong_runs);
        T_CHECK(c.soft == ANY_SOFT && c.hard == ANY_HARD && c.crashed == ANY_CRASHED && c.wrong_runs == ANY_WRONG_RUNS);
        /* The seed of scene 2 is the first whose flip crashes a lander that is flown by that guidance alone
         * before a descent of that seed without faults would have ended. Seeds before it either do not
         * crash, or crash far later, after a climb on full thrust until the fuel is gone. */
        T_CHECK(demo_seed(1) == DEMO_SEED && demo_seed(3) == DEMO_SEED && demo_seed(4) == DEMO_SEED);
        T_CHECK(demo_seed(2) == DEMO_SCENE2_SEED);
        for (uint64_t seed = 1; seed <= DEMO_SCENE2_SEED; seed++) {
            flight_t clean = fly(seed, 0, 0, 0);
            int crashed_in_time;

            snprintf(t_context, sizeof t_context, "the seed of scene 2, seed %llu", (unsigned long long)seed);
            T_CHECK(fault_plan(seed, 2, a, FAULTS_MAX) == 1);
            f = fly(seed, a[0].tick, a[0].arg, 0);
            flip_census(seed, seed, 0, &one);
            T_CHECK(one.crashed == (landing_class(f.touchdown) == LANDING_CRASHED ? 1 : 0));
            crashed_in_time = one.crashed == 1 && f.ticks <= clean.ticks;
            T_CHECK(crashed_in_time == (seed == DEMO_SCENE2_SEED ? 1 : 0));
            if (one.crashed == 1 && !crashed_in_time) {
                T_CHECK(f.ticks > 4 * clean.ticks); /* the long sort: a climb, then a fall */
            }
        }
        t_context[0] = '\0';
        /* The census is the client's flight too: with one flip and nothing that dies, every tick is
         * answered, so the client never leaves guidance. */
        for (uint64_t seed = 1; seed <= 20; seed++) {
            int n = fault_plan(seed, 2, a, FAULTS_MAX);
            uint32_t wrong;
            int64_t speed;

            snprintf(t_context, sizeof t_context, "census against the client's flight, seed %llu", (unsigned long long)seed);
            T_CHECK(n == 1);
            f = fly(seed, a[0].tick, a[0].arg, 0);
            (void)flip_alone_speed(seed, a[0].tick, a[0].arg, &wrong, &speed);
            T_CHECK(speed == f.touchdown && wrong == (uint32_t)f.wrong);
        }
    }

    /* No padding: what three replicas hold and answer is the same bytes. */
    t_context[0] = '\0';
    {
        guid_state_t s1;
        guid_state_t s2;
        guid_req_t rq = { GUID_MSG_TYPE, GUID_OP_STEP, 1, 500000, -20000 };
        guid_rep_t r1;
        guid_rep_t r2;

        memset(&s1, 0x00, sizeof s1);
        memset(&s2, 0x00, sizeof s2);
        memset(&r1, 0xAA, sizeof r1);
        memset(&r2, 0x55, sizeof r2);
        guid_step(&s1, &rq, &r1);
        guid_step(&s2, &rq, &r2);
        T_CHECK(memcmp(&s1, &s2, sizeof s1) == 0);
        T_CHECK(memcmp(&r1, &r2, sizeof r1) == 0);
        T_CHECK(r1.tick == 1 && r1.zero == 0);
    }
    return t_report("test_models");
}
