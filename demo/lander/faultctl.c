/*
 * faultctl <seed> <scene>
 * faultctl -o <seed> <scene>
 * faultctl -c <seed>
 * faultctl -d <scene>
 * faultctl -n <first seed> <last seed>
 * faultctl -l
 *
 * The faults of a demo scene (1 to 4), or of one run of the campaign (scene
 * 9), drawn from the seed (fault_plan() and campaign_plan() in
 * lander_model.c). PLAN.md 2.10 and section 7.4.
 *
 * With -c it prints what the campaign's report needs to know about the plan
 * of that seed and can only be worked out from the model, one line:
 *   plan: seed=<s> faults=<n> flips=<f> flips_harmless=<h> clean_hash=<hash>
 *         fault=<kind>@<tick>:<slot>[:<bit>[:harmless|harmful]] ...
 * A flip is "harmless" if, injected alone into a descent of that seed that
 * has no other fault, it changes no answer (flip_alone()); clean_hash is the
 * trajectory hash of the descent without faults.
 *
 * With -d it prints the seed the demo flies that scene with (demo_seed()).
 *
 * With -n it prints, for one flipped bit alone over that range of seeds,
 * how a lander ends that is flown by that guidance with nothing to check
 * it (flip_census(), worked out in the model), two lines:
 *   census: flip=scene2 seeds=<a>..<b> runs=<n> soft=<n> hard=<n> crashed=<n> wrong_runs=<n>
 *   census: flip=any_bit seeds=<a>..<b> runs=<n> soft=<n> hard=<n> crashed=<n> wrong_runs=<n>
 * The first is the flip of scene 2 of each seed, the second a flip of a bit
 * drawn from all 128 bits of the state. The demo's caption of scene 2
 * takes its "crashed in N of 200" from the first line.
 *
 * With -l it prints the two limits by which a touchdown is called a soft
 * landing, a hard landing or a crash (lander.h), one line, so that a
 * report can give them without holding numbers of its own:
 *   limits: soft_landing_max_mmps=<v> hard_landing_max_mmps=<v>
 *
 * Without -o it prints the plan, one line per fault, so that the log of a
 * run says what was injected and with which seed:
 *   faultctl: seed=<s> scene=<n> fault <i> of <k>: tick=<t> kind=<kind> slot=<slot> [bit=<b>]
 * With -o it prints only the options that plant those faults in
 * guidance_svc, for a script: -S <seed> -F <slot>:<kind>:<tick>[:<bit>] ...
 *
 * Every lander's service is given the same options. A service that runs
 * alone (unprotected, or restarted if it dies) takes every fault; each replica
 * of the protected group takes those of its own slot. A fault strikes while the request of its tick is handled, so the
 * same seed puts the same faults at the same ticks in every run, and a run
 * can be replayed from its seed.
 *
 * Why the faults travel on the command line and not as messages: a replica
 * answers nobody but its proxy (libtmr_replica, test S19), so no tool can
 * send one a message, and that is as it should be.
 */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lander.h"

int main(int argc, char **argv)
{
    fault_t plan[FAULTS_MAX];
    int only_options = argc == 4 && strcmp(argv[1], "-o") == 0;
    uint64_t seed;
    int scene;
    int n;

    if (argc == 3 && strcmp(argv[1], "-c") == 0) {
        int flips = 0;
        int harmless = 0;

        seed = strtoull(argv[2], NULL, 0);
        n = campaign_plan(seed, plan, FAULTS_MAX);
        for (int i = 0; i < n; i++) {
            uint32_t wrong;

            if (plan[i].kind == FAULT_FLIP) {
                flips++;
                (void)flip_alone(seed, plan[i].tick, plan[i].arg, &wrong);
                harmless += wrong == 0;
            }
        }
        printf("plan: seed=%" PRIu64 " faults=%d flips=%d flips_harmless=%d clean_hash=%016" PRIx64, seed, n, flips,
               harmless, clean_hash(seed));
        for (int i = 0; i < n; i++) {
            printf(" fault=%s@%u:%d", fault_kind_name(plan[i].kind), (unsigned)plan[i].tick, plan[i].slot);
            if (plan[i].kind == FAULT_FLIP) {
                uint32_t wrong;

                (void)flip_alone(seed, plan[i].tick, plan[i].arg, &wrong);
                printf(":%d:%s", plan[i].arg, wrong == 0 ? "harmless" : "harmful");
            } else if (plan[i].kind == FAULT_CORRUPT) {
                printf(":%d", plan[i].arg);
            }
        }
        printf("\n");
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "-l") == 0) {
        printf("limits: soft_landing_max_mmps=%d hard_landing_max_mmps=%d\n", LANDER_SOFT_MMPS, LANDER_SAFE_MMPS);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "-d") == 0) {
        printf("%" PRIu64 "\n", demo_seed(atoi(argv[2])));
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "-n") == 0) {
        uint64_t first = strtoull(argv[2], NULL, 0);
        uint64_t last = strtoull(argv[3], NULL, 0);

        for (int any = 0; any < 2 && last >= first; any++) {
            census_t c;

            flip_census(first, last, any, &c);
            printf("census: flip=%s seeds=%" PRIu64 "..%" PRIu64 " runs=%d soft=%d hard=%d crashed=%d wrong_runs=%d\n",
                   any ? "any_bit" : "scene2", first, last, c.soft + c.hard + c.crashed, c.soft, c.hard, c.crashed,
                   c.wrong_runs);
        }
        return 0;
    }
    if (argc != 3 && !only_options) {
        fprintf(stderr, "usage: faultctl [-o] <seed> <scene 1..%d, or %d for a run of the campaign>\n"
                        "       faultctl -c <seed>\n       faultctl -d <scene>\n"
                        "       faultctl -n <first seed> <last seed>\n       faultctl -l\n", DEMO_SCENES, CAMPAIGN_SCENE);
        return 2;
    }
    seed = strtoull(argv[argc - 2], NULL, 0);
    scene = atoi(argv[argc - 1]);
    if ((scene < 1 || scene > DEMO_SCENES) && scene != CAMPAIGN_SCENE) {
        fprintf(stderr, "faultctl: there are scenes 1 to %d, and %d for a run of the campaign\n", DEMO_SCENES,
                CAMPAIGN_SCENE);
        return 2;
    }
    n = fault_plan(seed, scene, plan, FAULTS_MAX);
    if (only_options) {
        printf("-S %" PRIu64, seed);
        for (int i = 0; i < n; i++) {
            printf(" -F %d:%s:%u", plan[i].slot, fault_kind_name(plan[i].kind), (unsigned)plan[i].tick);
            if (plan[i].kind == FAULT_FLIP || plan[i].kind == FAULT_CORRUPT) {
                printf(":%d", plan[i].arg);
            }
        }
        printf("\n");
        return 0;
    }
    if (n == 0) {
        printf("faultctl: seed=%" PRIu64 " scene=%d no faults\n", seed, scene);
    }
    for (int i = 0; i < n; i++) {
        printf("faultctl: seed=%" PRIu64 " scene=%d fault %d of %d: tick=%u kind=%s slot=%d", seed, scene, i + 1, n,
               (unsigned)plan[i].tick, fault_kind_name(plan[i].kind), plan[i].slot);
        if (plan[i].kind == FAULT_FLIP || plan[i].kind == FAULT_CORRUPT) {
            printf(" bit=%d", plan[i].arg);
        }
        printf("\n");
    }
    return 0;
}
