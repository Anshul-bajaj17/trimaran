/*
 * pumpctl: the faults and counts of the infusion pump simulation (a simulation, not a medical device).
 *
 * pumpctl <seed> <scene>
 * pumpctl -o <seed> <scene>
 * pumpctl -c <seed>
 * pumpctl -d <scene>
 * pumpctl -n <first seed> <last seed>
 * pumpctl -f <seed> <scene>
 * pumpctl -l
 *
 * The infusion pump simulation's faultctl (PLAN.md 6.8): the faults of a
 * scene (1 to 4), drawn from the seed (pump_fault_plan() in pump_model.c).
 *
 *   <seed> <scene>   the plan, one line per fault:
 *                      pumpctl: seed=<s> scene=<n> fault <i> of <k>: tick=<t> kind=<kind> slot=<slot> [bit=<b>]
 *   -o               only the options that plant those faults in dose_svc: -S <seed> -F <slot>:<kind>:<tick>[:<bit>] ...
 *   -c <seed>        the infusion of that seed without faults: clean: seed=<s> ticks=<t> clean_hash=<hash>
 *   -d <scene>       the seed the demo runs that scene with (pump_demo_seed())
 *   -n <a> <b>       one flipped bit alone, as scene 2 and as scene 5 draw it, over that range of seeds, worked
 *                    out in the model (pump_census()), two lines:
 *                      census: flip=scene<2|5> seeds=<a>..<b> runs=<n> as_prescribed=<n> under_infusion=<n>
 *                              over_infusion=<n> wrong_runs=<n> late_runs=<n>
 *                    late_runs: runs whose first wrong answer came 100 ticks or more after the flip, or never.
 *                    The captions of scenes 2 and 5 take their "over-infused in N of 200" from them.
 *   -f <seed> <scene>  what the first fault of that scene, a flipped bit, does on its own, worked out in the
 *                    model (pump_flip_alone()): an infusion of that seed run by the service alone, with
 *                    nothing to check it. One line, in the words of pump_sim's last line:
 *                      flip: seed=<s> scene=<n> tick=<t> bit=<b> outcome=<word> delivered_ul=<truth>
 *                            max_rate_ul=<r> wrong=<w> first_wrong=<tick or 0> capped=<0|1>
 *                    capped: the simulation ended the run at its cap (pump.h).
 *                    The tests compare a run on the target with it (S25) and work out from it what the
 *                    screen must show (S26).
 *   -l               the limits by which an infusion is named (pump.h), one line:
 *                      limits: prescribed_ul=<v> prescribed_rate_ul=<r> over_infusion_above_ul=<v> under_infusion_below_ul=<v> over_infusion_rate_above_ul=<r> run_capped_at_ul=<v> run_capped_at_ticks=<t>
 *                    The last two are not limits of an outcome: they are where the simulation itself ends a
 *                    run that its service does not end.
 *
 * Every pump's service is given the same options. A service that runs alone
 * takes every fault; each replica of the protected group takes those of its
 * own slot. The faults travel on the command line because a replica answers
 * nobody but its proxy.
 */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pump.h"

int main(int argc, char **argv)
{
    pfault_t plan[PFAULTS_MAX];
    int only_options = argc == 4 && strcmp(argv[1], "-o") == 0;
    uint64_t seed;
    int scene;
    int n;

    if (argc == 3 && strcmp(argv[1], "-c") == 0) {
        uint32_t ticks;
        uint64_t h;

        seed = strtoull(argv[2], NULL, 0);
        h = pump_clean_hash(seed, &ticks);
        printf("clean: seed=%" PRIu64 " ticks=%u clean_hash=%016" PRIx64 "\n", seed, (unsigned)ticks, h);
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "-l") == 0) {
        printf("limits: prescribed_ul=%d prescribed_rate_ul=%d over_infusion_above_ul=%lld under_infusion_below_ul=%lld "
               "over_infusion_rate_above_ul=%lld run_capped_at_ul=%lld run_capped_at_ticks=%d\n", PUMP_RX_VOLUME_UL,
               PUMP_RX_RATE_UL, (long long)pump_over_infusion_volume_ul(),
               (long long)PUMP_RX_VOLUME_UL * (1000 - PUMP_DOSE_TOL_PERMILLE) / 1000,
               (long long)PUMP_RX_RATE_UL * (1000 + PUMP_RATE_TOL_PERMILLE) / 1000, (long long)pump_cap_volume_ul(),
               PUMP_MAX_TICKS);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "-d") == 0) {
        printf("%" PRIu64 "\n", pump_demo_seed(atoi(argv[2])));
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "-f") == 0) {
        uint32_t wrong, first;
        int64_t vol;
        int32_t mr;
        int o;

        seed = strtoull(argv[2], NULL, 0);
        scene = atoi(argv[3]);
        if (pump_fault_plan(seed, scene, plan, PFAULTS_MAX) < 1 || plan[0].kind != PFAULT_FLIP) {
            fprintf(stderr, "pumpctl: the first fault of scene %d is not a flipped bit\n", scene);
            return 2;
        }
        o = pump_flip_alone(seed, plan[0].tick, plan[0].arg, &wrong, &first, &vol, &mr);
        printf("flip: seed=%" PRIu64 " scene=%d tick=%u bit=%d outcome=%s delivered_ul=%lld max_rate_ul=%d wrong=%u "
               "first_wrong=%u capped=%d\n", seed, scene, (unsigned)plan[0].tick, plan[0].arg, pump_outcome_name(o),
               (long long)vol, (int)mr, (unsigned)wrong, (unsigned)first, pump_capped(vol));
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "-n") == 0) {
        uint64_t first = strtoull(argv[2], NULL, 0);
        uint64_t last = strtoull(argv[3], NULL, 0);
        if (last < first) {
            return 2;
        }
        for (int sc = 2; sc <= PUMP_SCRUB_SCENE; sc += PUMP_SCRUB_SCENE - 2) {
            pump_census_t c;

            pump_census(first, last, sc, &c);
            printf("census: flip=scene%d seeds=%" PRIu64 "..%" PRIu64 " runs=%d as_prescribed=%d under_infusion=%d "
                   "over_infusion=%d wrong_runs=%d late_runs=%d\n", sc, first, last,
                   c.as_prescribed + c.under_infusion + c.over_infusion, c.as_prescribed, c.under_infusion,
                   c.over_infusion, c.wrong_runs, c.late_runs);
        }
        return 0;
    }
    if (argc != 3 && !only_options) {
        fprintf(stderr, "usage: pumpctl [-o] <seed> <scene 1..%d>\n       pumpctl -c <seed>\n       pumpctl -d <scene>\n"
                        "       pumpctl -n <first seed> <last seed>\n       pumpctl -f <seed> <scene>\n       pumpctl -l\n",
                PUMP_SCENES);
        return 2;
    }
    seed = strtoull(argv[argc - 2], NULL, 0);
    scene = atoi(argv[argc - 1]);
    if (scene < 1 || scene > PUMP_SCENES) {
        fprintf(stderr, "pumpctl: there are scenes 1 to %d\n", PUMP_SCENES);
        return 2;
    }
    n = pump_fault_plan(seed, scene, plan, PFAULTS_MAX);
    if (only_options) {
        printf("-S %" PRIu64, seed);
        for (int i = 0; i < n; i++) {
            printf(" -F %d:%s:%u", plan[i].slot, pfault_kind_name(plan[i].kind), (unsigned)plan[i].tick);
            if (plan[i].kind == PFAULT_FLIP || plan[i].kind == PFAULT_CORRUPT) {
                printf(":%d", plan[i].arg);
            }
        }
        printf("\n");
        return 0;
    }
    if (n == 0) {
        printf("pumpctl: seed=%" PRIu64 " scene=%d no faults\n", seed, scene);
    }
    for (int i = 0; i < n; i++) {
        printf("pumpctl: seed=%" PRIu64 " scene=%d fault %d of %d: tick=%u kind=%s slot=%d", seed, scene, i + 1, n,
               (unsigned)plan[i].tick, pfault_kind_name(plan[i].kind), plan[i].slot);
        if (plan[i].kind == PFAULT_FLIP || plan[i].kind == PFAULT_CORRUPT) {
            printf(" bit=%d", plan[i].arg);
        }
        printf("\n");
    }
    return 0;
}
