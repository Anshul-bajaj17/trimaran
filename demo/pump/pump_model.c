/*
 * The infusion pump simulation's models: the dose law, the pump, the
 * outcome, the fault plans. Pure C11; see pump.h. A simulation, not a
 * medical device.
 */
#include "pump.h"

#include <string.h>

uint64_t pump_mix(uint64_t x)
{
    x += 0x9E3779B97F4A7C15ull;
    x ^= x >> 30;
    x *= 0xBF58476D1CE4E5B9ull;
    x ^= x >> 27;
    x *= 0x94D049BB133111EBull;
    x ^= x >> 31;
    return x;
}

static int32_t clamp32(int64_t v, int32_t lo, int32_t hi)
{
    return v < lo ? lo : v > hi ? hi : (int32_t)v;
}

void dose_init(dose_state_t *st)
{
    memset(st, 0, sizeof *st);
    st->phase = DOSE_PHASE_RAMP;
    st->rx_volume_ul = PUMP_RX_VOLUME_UL;
    st->rx_rate_ul = PUMP_RX_RATE_UL;
}

/*
 * The dose law. The service adds the measured flow to its own count of what
 * has been delivered, and from the prescription and that count works out the
 * rate for this tick: stepped up at the start, the prescribed rate in the
 * middle, the volume that is left spread over PUMP_TAPER_TICKS at the end,
 * and 0 once the prescribed volume is in. The count is what a restarted
 * replica must be given before it can answer as the others do: a service
 * that starts again from 0 delivers the whole prescription again.
 */
void dose_step(dose_state_t *st, const dose_req_t *req, dose_rep_t *rep)
{
    int64_t remaining;
    int64_t rate;

    st->delivered_ul = clamp32((int64_t)st->delivered_ul + req->flow_ul, INT32_MIN, INT32_MAX);
    remaining = (int64_t)st->rx_volume_ul - st->delivered_ul;
    if (st->phase == DOSE_PHASE_DONE || remaining <= 0) {
        st->phase = DOSE_PHASE_DONE;
        rate = 0;
    } else {
        int64_t target = clamp32(st->rx_rate_ul, 0, PUMP_MAX_RATE_UL);
        int64_t taper = remaining / PUMP_TAPER_TICKS;

        if (st->phase == DOSE_PHASE_RAMP && (int64_t)st->rate_ul + PUMP_RAMP_STEP_UL < target) {
            rate = (int64_t)st->rate_ul + PUMP_RAMP_STEP_UL;
            if (rate < 0) {
                rate = 0;
            }
        } else {
            rate = target;
            st->phase = DOSE_PHASE_RUN;
        }
        if (taper < PUMP_MIN_RATE_UL) {
            taper = PUMP_MIN_RATE_UL;
        }
        if (taper < rate) {
            rate = taper;
            st->phase = DOSE_PHASE_TAPER;
        }
        if (rate > remaining) {
            rate = remaining;
        }
    }
    st->rate_ul = (int32_t)rate;
    st->tick = req->tick;

    memset(rep, 0, sizeof *rep);
    rep->tick = req->tick;
    rep->rate_ul = (int32_t)rate;
    rep->phase = st->phase;
}

void pump_init(pump_t *p)
{
    memset(p, 0, sizeof *p);
}

int32_t pump_step(pump_t *p, int32_t rate_ul, uint64_t seed)
{
    int32_t rate = clamp32(rate_ul, 0, PUMP_MAX_RATE_UL);
    int64_t dev = (int64_t)(pump_mix(seed * 0x100000001B3ull + p->tick) % 41u) - 20; /* per mille */
    int32_t flow = (int32_t)(rate + rate * dev / 1000);

    if (rate > p->max_rate_ul) {
        p->max_rate_ul = rate;
    }
    p->delivered_ul += flow;
    p->tick++;
    return flow;
}

int64_t pump_over_infusion_volume_ul(void)
{
    return (int64_t)PUMP_RX_VOLUME_UL * (1000 + PUMP_DOSE_TOL_PERMILLE) / 1000;
}

int64_t pump_cap_volume_ul(void)
{
    return (int64_t)PUMP_RX_VOLUME_UL * PUMP_CAP_TIMES;
}

int pump_capped(int64_t delivered_ul)
{
    return delivered_ul >= pump_cap_volume_ul();
}

int pump_outcome(int64_t delivered_ul, int32_t max_rate_ul, int alarmed)
{
    if (delivered_ul > pump_over_infusion_volume_ul()
        || (int64_t)max_rate_ul * 1000 > (int64_t)PUMP_RX_RATE_UL * (1000 + PUMP_RATE_TOL_PERMILLE)) {
        return PUMP_OVER_INFUSION;
    }
    if (alarmed) {
        return PUMP_ALARM;
    }
    if (delivered_ul * 1000 < (int64_t)PUMP_RX_VOLUME_UL * (1000 - PUMP_DOSE_TOL_PERMILLE)) {
        return PUMP_UNDER_INFUSION;
    }
    return PUMP_AS_PRESCRIBED;
}

const char *pump_outcome_name(int outcome)
{
    static const char *const names[] = { "RUNNING", "DELIVERED_AS_PRESCRIBED", "UNDER_INFUSION", "OVER_INFUSION",
                                         "STOPPED_WITH_ALARM" };

    return outcome >= PUMP_RUNNING && outcome <= PUMP_ALARM ? names[outcome] : "?";
}

static uint64_t fnv(uint64_t h, int64_t v)
{
    for (int i = 0; i < 8; i++) {
        h ^= (uint64_t)v >> (8 * i) & 0xFFu;
        h *= 0x100000001B3ull;
    }
    return h;
}

uint64_t pump_hash(uint64_t h, const pump_t *p, int32_t rate_ul)
{
    h = fnv(h, p->tick);
    h = fnv(h, p->delivered_ul);
    return fnv(h, rate_ul);
}

static const char *const kind_names[] = { "none", "flip", "corrupt", "crash", "hang", "exitget", "hangget" };

const char *pfault_kind_name(int kind)
{
    return kind >= 0 && kind < (int)(sizeof kind_names / sizeof kind_names[0]) ? kind_names[kind] : "?";
}

int pfault_kind_parse(const char *name)
{
    for (int i = 1; i < (int)(sizeof kind_names / sizeof kind_names[0]); i++) {
        if (strcmp(name, kind_names[i]) == 0) {
            return i;
        }
    }
    return PFAULT_NONE;
}

/* Bit 96 of dose_state_t is bit 0 of the prescribed rate, its fourth word. */
#define RX_RATE_BIT0 96
/* Bit 64 is bit 0 of the prescribed volume, its third word. */
#define RX_VOLUME_BIT0 64

int pump_fault_plan(uint64_t seed, int scene, pfault_t *out, int max)
{
    uint64_t r1 = pump_mix(seed ^ 0xD1B54A32D192ED03ull);
    uint64_t r2 = pump_mix(r1);
    uint64_t r3 = pump_mix(r2);
    uint32_t t;
    int n = 0;

    if (max < 3) {
        return 0;
    }
    switch (scene) {
    case 2:
        t = 60u + (uint32_t)(r1 % 40u);
        out[n++] = (pfault_t){ t, PFAULT_FLIP, 0, (int)((r1 >> 20) % DOSE_STATE_BITS) };
        break;
    case 3:
        t = 60u + (uint32_t)(r1 % 40u) + 90u + (uint32_t)(r2 % 30u);
        out[n++] = (pfault_t){ t, PFAULT_CRASH, 1, 0 };
        t += 90u + (uint32_t)(r3 % 30u);
        out[n++] = (pfault_t){ t, PFAULT_HANG, 2, 0 };
        break;
    case 4:
        t = 80u + (uint32_t)(r1 % 60u);
        out[n++] = (pfault_t){ t, PFAULT_FLIP, 0, RX_RATE_BIT0 + (int)((r1 >> 20) % 8u) };
        out[n++] = (pfault_t){ t + 3u, PFAULT_HANG, 1, 0 };
        break;
    case 5:
        t = 60u + (uint32_t)(r1 % 40u);
        out[n++] = (pfault_t){ t, PFAULT_FLIP, 0, RX_VOLUME_BIT0 + (int)((r1 >> 20) % 32u) };
        break;
    default:
        break;
    }
    return n;
}

/* An infusion run by the service alone, with at most one flipped bit; the loop of pump_sim without the
 * messages. Fills in the pump and the counts; returns the outcome. */
static int run_alone(uint64_t seed, uint32_t flip_tick, int bit, pump_t *p, uint64_t *hash, uint32_t *wrong,
                     uint32_t *first_wrong)
{
    dose_state_t st;
    dose_state_t oracle;
    int32_t flow = 0;

    dose_init(&st);
    dose_init(&oracle);
    pump_init(p);
    *hash = PUMP_HASH0;
    *wrong = 0;
    *first_wrong = 0;
    while (p->tick < PUMP_MAX_TICKS) {
        dose_req_t rq = { DOSE_MSG_TYPE, DOSE_OP_STEP, p->tick + 1, flow, 0 };
        dose_rep_t rep;
        dose_rep_t want;

        if (rq.tick == flip_tick) {
            uint8_t *b = (uint8_t *)&st;

            b[bit / 8] ^= (uint8_t)(1u << (bit % 8));
        }
        dose_step(&st, &rq, &rep);
        dose_step(&oracle, &rq, &want);
        if (memcmp(&rep, &want, sizeof rep) != 0) {
            if ((*wrong)++ == 0) {
                *first_wrong = rq.tick;
            }
        }
        if (rep.phase == DOSE_PHASE_DONE && rep.rate_ul == 0) {
            break;
        }
        flow = pump_step(p, rep.rate_ul, seed);
        *hash = pump_hash(*hash, p, rep.rate_ul);
        if (pump_capped(p->delivered_ul)) {
            break; /* the simulation's cap; below it only the service ends the run */
        }
    }
    return pump_outcome(p->delivered_ul, p->max_rate_ul, 0);
}

int pump_flip_alone(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong, uint32_t *first_wrong,
                    int64_t *delivered_ul, int32_t *max_rate_ul)
{
    uint64_t h;
    pump_t p;
    int o = run_alone(seed, tick, bit, &p, &h, wrong, first_wrong);

    *delivered_ul = p.delivered_ul;
    *max_rate_ul = p.max_rate_ul;
    return o;
}

uint64_t pump_clean_hash(uint64_t seed, uint32_t *ticks)
{
    uint32_t wrong, first;
    uint64_t h;
    pump_t p;

    (void)run_alone(seed, 0, 0, &p, &h, &wrong, &first);
    if (ticks != NULL) {
        *ticks = p.tick;
    }
    return h;
}

/* Whether the flip of that scene and seed, alone, ends in an over-infusion; and whether it was late. */
static int flip_of(uint64_t seed, int scene, int *late, uint32_t *wrong)
{
    pfault_t plan[PFAULTS_MAX];
    uint32_t fw;
    int64_t vol;
    int32_t mr;
    int o;

    (void)pump_fault_plan(seed, scene, plan, PFAULTS_MAX);
    o = pump_flip_alone(seed, plan[0].tick, plan[0].arg, wrong, &fw, &vol, &mr);
    *late = fw == 0 || fw >= plan[0].tick + PUMP_LATE_TICKS;
    return o;
}

void pump_census(uint64_t first, uint64_t last, int scene, pump_census_t *c)
{
    memset(c, 0, sizeof *c);
    for (uint64_t seed = first; seed <= last; seed++) {
        uint32_t wrong;
        int late;

        switch (flip_of(seed, scene, &late, &wrong)) {
        case PUMP_OVER_INFUSION:
            c->over_infusion++;
            break;
        case PUMP_UNDER_INFUSION:
            c->under_infusion++;
            break;
        default:
            c->as_prescribed++;
            break;
        }
        c->wrong_runs += wrong > 0;
        c->late_runs += late;
    }
}

uint64_t pump_demo_seed(int scene)
{
    if (scene == 2 || scene == PUMP_SCRUB_SCENE) {
        for (uint64_t seed = 1; seed < 100000; seed++) {
            uint32_t wrong;
            int late;

            if (flip_of(seed, scene, &late, &wrong) == PUMP_OVER_INFUSION && (scene == 2 || late)) {
                return seed;
            }
        }
    }
    return PUMP_DEMO_SEED;
}
