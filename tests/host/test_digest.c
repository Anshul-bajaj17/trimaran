/*
 * Host unit test for the state digest (src/core/digest.c): the published
 * FNV-1a 64-bit test values, and the two properties the proxy relies on.
 */
#include "test.h"
#include "digest.h"

#include <string.h>

int main(void)
{
    static uint8_t a[4096];
    static uint8_t b[4096];

    T_CHECK(tmr_digest64("", 0) == UINT64_C(0xcbf29ce484222325));
    T_CHECK(tmr_digest64("a", 1) == UINT64_C(0xaf63dc4c8601ec8c));
    T_CHECK(tmr_digest64("foobar", 6) == UINT64_C(0x85944171f73967e8));

    /* Equal bytes at different addresses give equal digests. */
    for (size_t i = 0; i < sizeof a; i++) {
        a[i] = (uint8_t)(i * 7u + 3u);
    }
    memcpy(b, a, sizeof b);
    T_CHECK(tmr_digest64(a, sizeof a) == tmr_digest64(b, sizeof b));

    /* One flipped bit anywhere changes the digest; so does one byte more or less. */
    for (size_t i = 0; i < sizeof b; i++) {
        for (unsigned bit = 0; bit < 8; bit++) {
            b[i] ^= (uint8_t)(1u << bit);
            T_CHECK(tmr_digest64(a, sizeof a) != tmr_digest64(b, sizeof b));
            b[i] ^= (uint8_t)(1u << bit);
        }
    }
    T_CHECK(tmr_digest64(a, sizeof a) != tmr_digest64(a, sizeof a - 1));
    return t_report("test_digest");
}
