/*
 * Test harness for the host unit tests: counted checks and nothing else.
 * A test file sets t_context while it walks generated cases, so a failure
 * says which case it was in. Only the first 20 failures are printed.
 */
#ifndef TMR_TEST_H
#define TMR_TEST_H

#include <stdio.h>

static unsigned long t_checks;
static unsigned long t_failures;
static char t_context[256];

#define T_CHECK(cond)                                                                   \
    do {                                                                                \
        t_checks++;                                                                     \
        if (!(cond)) {                                                                  \
            if (t_failures++ < 20) {                                                    \
                fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
                if (t_context[0] != '\0') {                                             \
                    fprintf(stderr, "    in case: %s\n", t_context);                    \
                }                                                                       \
            }                                                                           \
        }                                                                               \
    } while (0)

/* Prints the totals and PASS or FAIL; returns the process exit status. */
static inline int t_report(const char *name)
{
    printf("%s: %lu checks, %lu failed\n", name, t_checks, t_failures);
    printf("%s\n", t_failures == 0 ? "PASS" : "FAIL");
    return t_failures == 0 ? 0 : 1;
}

#endif
