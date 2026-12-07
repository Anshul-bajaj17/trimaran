/*
 * The lander demo's models: guidance law, plant, backup law, sensor noise,
 * fault plan. Pure C11; see lander.h.
 */
#include "lander.h"

#include <string.h>

uint64_t demo_mix(uint64_t x)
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

/*
 * The guidance law. A velocity profile that slows the descent as the ground
 * comes near, v_ref = -(h/12 + 0.8 m/s), followed by a proportional and
 * integral controller on the velocity error, with gravity fed forward.
 * The altitude is low-pass filtered, so the state matters from one tick to
 * the next: the filter and the integral are what a restarted replica must
 * be given before it can answer as the others do.
 */
void guid_step(guid_state_t *st, const guid_req_t *req, guid_rep_t *rep)
{
    int64_t v_ref;
    int64_t err;
    int64_t accel;

    if (st->tick == 0) {
        st->alt_f = req->alt_mm;
    } else {
        st->alt_f = (int32_t)(st->alt_f + ((int64_t)req->alt_mm - st->alt_f) / 4);
    }
    v_ref = -((st->alt_f > 0 ? (int64_t)st->alt_f : 0) / 12 + 800);
    err = v_ref - req->vel_mmps; /* positive: falling too fast */
    accel = LANDER_G_MMPS2 + (3 * err) / 2 + st->integ / 4;
    /* The integral grows only while the engine can still follow it, so that it does not wind up. */
    if (accel > 0 && accel < LANDER_AMAX_MMPS2) {
        st->integ = clamp32((int64_t)st->integ + err / 10, -40000, 40000);
    }
    st->phase = st->alt_f > 30000 ? GUID_PHASE_BRAKING : GUID_PHASE_TERMINAL;
    st->tick = req->tick;

    memset(rep, 0, sizeof *rep);
    rep->tick = req->tick;
    rep->throttle = clamp32(accel * 1000 / LANDER_AMAX_MMPS2, 0, 1000);
    rep->phase = st->phase;
}

int landing_class(int64_t touchdown_mmps)
{
    return touchdown_mmps <= LANDER_SOFT_MMPS ? LANDING_SOFT : touchdown_mmps <= LANDER_SAFE_MMPS ? LANDING_HARD
                                                                                                  : LANDING_CRASHED;
}

const char *landing_name(int landing)
{
    static const char *const names[] = { "NOT_DOWN", "SOFT_LANDING", "HARD_LANDING", "CRASHED" };

    return landing >= LANDING_NONE && landing <= LANDING_CRASHED ? names[landing] : "?";
}

void lander_init(lander_t *l)
{
    l->alt_mm = LANDER_ALT0_MM;
    l->vel_mmps = LANDER_VEL0_MMPS;
    l->fuel = LANDER_FUEL0;
    l->tick = 0;
}

int lander_step(lander_t *l, int32_t throttle)
{
    int64_t thrust = 0;

    if (throttle < 0) {
        throttle = 0;
    } else if (throttle > 1000) {
        throttle = 1000;
    }
    if (l->fuel >= throttle) {
        l->fuel -= throttle;
        thrust = (int64_t)throttle * LANDER_AMAX_MMPS2 / 1000;
    } else {
        l->fuel = 0;
    }
    l->vel_mmps += (thrust - LANDER_G_MMPS2) / 10;
    l->alt_mm += l->vel_mmps / 10;
    l->tick++;
    return l->alt_mm <= 0;
}

void lander_measure(const lander_t *l, uint64_t seed, int32_t *alt_mm, int32_t *vel_mmps)
{
    uint64_t r = demo_mix(seed * 0x100000001B3ull + l->tick);

    *alt_mm = clamp32(l->alt_mm + (int64_t)(r % 601u) - 300, INT32_MIN, INT32_MAX);
    *vel_mmps = clamp32(l->vel_mmps + (int64_t)((r >> 32) % 101u) - 50, INT32_MIN, INT32_MAX);
}

/*
 * The backup law: no filter, no integral, a profile that arrives faster.
 * It needs nothing from earlier ticks, so it can take over at any moment.
 */
int32_t lander_backup_law(int32_t alt_mm, int32_t vel_mmps)
{
    int64_t v_ref = -((alt_mm > 0 ? (int64_t)alt_mm : 0) / 10 + 2800);
    int64_t accel = LANDER_G_MMPS2 + 2 * (v_ref - vel_mmps);

    return clamp32(accel * 1000 / LANDER_AMAX_MMPS2, 0, 1000);
}

static uint64_t fnv(uint64_t h, int64_t v)
{
    for (int i = 0; i < 8; i++) {
        h ^= (uint64_t)v >> (8 * i) & 0xFFu;
        h *= 0x100000001B3ull;
    }
    return h;
}

uint64_t lander_hash(uint64_t h, const lander_t *l, int32_t throttle)
{
    h = fnv(h, l->tick);
    h = fnv(h, l->alt_mm);
    h = fnv(h, l->vel_mmps);
    return fnv(h, throttle);
}

static const char *const kind_names[] = { "none", "flip", "corrupt", "crash", "hang", "exitget", "hangget" };

const char *fault_kind_name(int kind)
{
    return kind >= 0 && kind < (int)(sizeof kind_names / sizeof kind_names[0]) ? kind_names[kind] : "?";
}

int fault_kind_parse(const char *name)
{
    for (int i = 1; i < (int)(sizeof kind_names / sizeof kind_names[0]); i++) {
        if (strcmp(name, kind_names[i]) == 0) {
            return i;
        }
    }
    return FAULT_NONE;
}

/*
 * The bit a flip goes to in the demo's scenes: one of bits 16 to 23 of the
 * integral term (bits 112 to 119 of guid_state_t; the integral is its
 * fourth word). The range is chosen, not the bit: a flip there changes the
 * next answer, so every scene with a flip shows one. The campaign does not
 * choose: its flips go to any of the 128 bits of the state (campaign_plan()). How much harm it does depends on
 * the bit, so the seed decides. In the host model, for flips at ticks 60 to
 * 140 and seeds 1 to 5, a lander that flies by the corrupted guidance alone
 * landed after 330 of 340 flips of bits 16 to 19, with a longer descent,
 * and crashed after every one of the 340 flips of bits 20 to 23
 * (tests/host/test_models.c checks the second half).
 */
static int flip_bit(uint64_t r)
{
    return 96 + 16 + (int)(r % 8u);
}

int fault_plan(uint64_t seed, int scene, fault_t *out, int max)
{
    uint64_t r1 = demo_mix(seed ^ 0xD1B54A32D192ED03ull);
    uint64_t r2 = demo_mix(r1);
    uint64_t r3 = demo_mix(r2);
    uint32_t t;
    int n = 0;

    if (scene == CAMPAIGN_SCENE) {
        return campaign_plan(seed, out, max);
    }
    if (max < 3) {
        return 0;
    }
    switch (scene) {
    case 2:
        t = 60u + (uint32_t)(r1 % 40u);
        out[n++] = (fault_t){ t, FAULT_FLIP, 0, flip_bit(r1 >> 20) };
        break;
    case 3:
        /* The ticks the crash and the hang had when they followed the flip in one scene (stage 5). */
        t = 60u + (uint32_t)(r1 % 40u) + 90u + (uint32_t)(r2 % 30u);
        out[n++] = (fault_t){ t, FAULT_CRASH, 1, 0 };
        t += 90u + (uint32_t)(r3 % 30u);
        out[n++] = (fault_t){ t, FAULT_HANG, 2, 0 };
        break;
    case 4:
        t = 80u + (uint32_t)(r1 % 60u);
        out[n++] = (fault_t){ t, FAULT_FLIP, 0, flip_bit(r1 >> 20) };
        out[n++] = (fault_t){ t + 3u, FAULT_HANG, 1, 0 };
        break;
    default:
        break;
    }
    return n;
}

int campaign_plan(uint64_t seed, fault_t *out, int max)
{
    static const int kinds[] = { FAULT_FLIP, FAULT_CORRUPT, FAULT_CRASH, FAULT_HANG };
    uint64_t r = demo_mix(seed ^ 0xC2B2AE3D27D4EB4Full);
    int n = 1 + (int)(r % CAMPAIGN_FAULTS_MAX);

    if (max < n) {
        return 0;
    }
    for (int i = 0; i < n; i++) {
        fault_t f;
        int at = i;

        r = demo_mix(r);
        f.kind = kinds[r % 4u];
        f.slot = (int)((r >> 8) % 3u);
        f.arg = (f.kind == FAULT_FLIP || f.kind == FAULT_CORRUPT) ? (int)((r >> 16) % 128u) : 0;
        f.tick = CAMPAIGN_TICK_MIN + (uint32_t)((r >> 32) % CAMPAIGN_TICK_SPAN);
        /* No two at the same tick: move a later one on until its tick is free. */
        for (int k = 0; k < i; k++) {
            if (out[k].tick == f.tick) {
                f.tick++;
                k = -1;
            }
        }
        /* Kept in the order of the ticks. */
        while (at > 0 && out[at - 1].tick > f.tick) {
            out[at] = out[at - 1];
            at--;
        }
        out[at] = f;
    }
    return n;
}

uint64_t demo_seed(int scene)
{
    return scene == 2 ? DEMO_SCENE2_SEED : DEMO_SEED;
}

void flip_census(uint64_t first, uint64_t last, int any_bit, census_t *c)
{
    memset(c, 0, sizeof *c);
    for (uint64_t seed = first; seed <= last; seed++) {
        fault_t plan[FAULTS_MAX];
        uint32_t wrong;
        int64_t speed;
        int bit;

        (void)fault_plan(seed, 2, plan, FAULTS_MAX);
        bit = any_bit ? (int)(demo_mix(seed ^ 0x9E3779B97F4A7C15ull) % 128u) : plan[0].arg;
        if (flip_alone_speed(seed, plan[0].tick, bit, &wrong, &speed) == OUTCOME_FLYING) {
            continue; /* cannot happen: every descent ends within LANDER_MAX_TICKS (host test) */
        }
        switch (landing_class(speed)) {
        case LANDING_SOFT:
            c->soft++;
            break;
        case LANDING_HARD:
            c->hard++;
            break;
        default:
            c->crashed++;
            break;
        }
        c->wrong_runs += wrong > 0;
    }
}

int flip_alone(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong)
{
    int64_t speed;

    return flip_alone_speed(seed, tick, bit, wrong, &speed);
}

int flip_alone_speed(uint64_t seed, uint32_t tick, int bit, uint32_t *wrong, int64_t *touchdown_mmps)
{
    guid_state_t st = { 0, 0, 0, 0 };
    guid_state_t oracle = { 0, 0, 0, 0 };
    lander_t l;
    int down = 0;

    *wrong = 0;
    lander_init(&l);
    while (!down && l.tick < LANDER_MAX_TICKS) {
        guid_req_t rq = { GUID_MSG_TYPE, GUID_OP_STEP, l.tick + 1, 0, 0 };
        guid_rep_t rep;
        guid_rep_t want;

        lander_measure(&l, seed, &rq.alt_mm, &rq.vel_mmps);
        if (rq.tick == tick) {
            uint8_t *b = (uint8_t *)&st;

            b[bit / 8] ^= (uint8_t)(1u << (bit % 8));
        }
        guid_step(&st, &rq, &rep);
        guid_step(&oracle, &rq, &want);
        if (memcmp(&rep, &want, sizeof rep) != 0) {
            (*wrong)++;
        }
        down = lander_step(&l, rep.throttle);
    }
    *touchdown_mmps = -l.vel_mmps;
    return !down ? OUTCOME_FLYING : -l.vel_mmps <= LANDER_SAFE_MMPS ? OUTCOME_LANDED : OUTCOME_CRASHED;
}

uint64_t clean_hash(uint64_t seed)
{
    guid_state_t st = { 0, 0, 0, 0 };
    uint64_t h = LANDER_HASH0;
    lander_t l;
    int down = 0;

    lander_init(&l);
    while (!down && l.tick < LANDER_MAX_TICKS) {
        guid_req_t rq = { GUID_MSG_TYPE, GUID_OP_STEP, l.tick + 1, 0, 0 };
        guid_rep_t rep;

        lander_measure(&l, seed, &rq.alt_mm, &rq.vel_mmps);
        guid_step(&st, &rq, &rep);
        down = lander_step(&l, rep.throttle);
        h = lander_hash(h, &l, rep.throttle);
    }
    return h;
}

int32_t client_throttle(client_t *c, uint32_t tick, int answered, int32_t guided, int32_t alt_mm, int32_t vel_mmps)
{
    if (answered) {
        if (c->on_backup) {
            c->returns++;
        }
        c->on_backup = 0;
        c->backup_since = 0;
        return guided;
    }
    c->refused++;
    if (!c->on_backup) {
        c->on_backup = 1;
        c->backup_since = tick;
        if (c->backup_from == 0) {
            c->backup_from = tick;
        }
    }
    return lander_backup_law(alt_mm, vel_mmps);
}
