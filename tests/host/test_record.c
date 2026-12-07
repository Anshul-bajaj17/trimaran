/*
 * Host unit test for the record of a proxy that runs with -k (src/core/record.c; PLAN.md 13.13): a copy
 * that is written is read back as it was; the newer of two copies counts; a torn copy is ignored, wherever
 * it is torn; a file that is not a record is no record.
 */
#include "test.h"
#include "record.h"

#include <stdlib.h>
#include <string.h>

static uint32_t rnd_state = 12345u;

static uint32_t rnd(void)
{
    rnd_state = rnd_state * 1664525u + 1013904223u;
    return rnd_state >> 8;
}

static tk_record_t sample(unsigned i)
{
    static const char *const services[] = { "counter", "a", "lander/guidance-2.x_y", "Pump.A" };
    static const char *const reasons[] = { "", "no_majority", "restart_budget", "fewer_than_two_agree", "fatal", "a1_B2" };
    tk_record_t r;

    memset(&r, 0, sizeof r);
    snprintf(r.service, sizeof r.service, "%s", services[i % 4u]);
    r.seq = (uint64_t)rnd() * 65536u + i;
    r.phase = (tk_phase_t)(1u + i % (TK_PHASE_COUNT - 1u));
    snprintf(r.reason, sizeof r.reason, "%s", reasons[i % 6u]);
    r.starts = rnd() % 9u;
    r.owners = rnd() % 1000u;
    r.digest = ((uint64_t)rnd() << 40) ^ ((uint64_t)rnd() << 16) ^ rnd();
    for (int s = 0; s < TK_SLOTS; s++) {
        r.gen[s] = rnd() % 70000u;
        r.pid[s] = (int32_t)(rnd() % 0x7fffffu);
        r.old_gen[s] = rnd() % 70000u;
        r.old_pid[s] = i % 3u == 0 ? 0 : (int32_t)(rnd() % 0x7fffffu);
    }
    return r;
}

static bool same(const tk_record_t *a, const tk_record_t *b)
{
    if (strcmp(a->service, b->service) != 0 || a->seq != b->seq || a->phase != b->phase || strcmp(a->reason, b->reason) != 0 || a->starts != b->starts
        || a->owners != b->owners || a->digest != b->digest) {
        return false;
    }
    for (int s = 0; s < TK_SLOTS; s++) {
        if (a->gen[s] != b->gen[s] || a->pid[s] != b->pid[s] || a->old_gen[s] != b->old_gen[s] || a->old_pid[s] != b->old_pid[s]) {
            return false;
        }
    }
    return true;
}

int main(void)
{
    char a[TK_RECORD_COPY], b[TK_RECORD_COPY], t[TK_RECORD_COPY];
    tk_record_t r, got, older, newer;

    /* The names a test script and the status device show. */
    T_CHECK(strcmp(tk_phase_name(TK_FORMING), "FORMING") == 0);
    T_CHECK(strcmp(tk_phase_name(TK_SERVING), "SERVING") == 0);
    T_CHECK(strcmp(tk_phase_name(TK_TAKEOVER), "TAKEOVER") == 0);
    T_CHECK(strcmp(tk_phase_name(TK_SAFE_STOP), "SAFE_STOP") == 0);
    T_CHECK(strcmp(tk_phase_name(TK_ENDED), "ENDED") == 0);

    /* Written, read. */
    for (unsigned i = 0; i < 500; i++) {
        size_t n;

        snprintf(t_context, sizeof t_context, "sample %u", i);
        r = sample(i);
        n = tk_record_encode(&r, a);
        T_CHECK(n > 0 && n < TK_RECORD_COPY);
        T_CHECK(n == strlen(a)); /* text, then zero bytes */
        memset(&got, 0xAA, sizeof got);
        T_CHECK(tk_record_decode(a, &got));
        T_CHECK(same(&r, &got));
        T_CHECK(strstr(a, "phase=") != NULL && strstr(a, tk_phase_name(r.phase)) != NULL); /* a person can read it */
        T_CHECK(strncmp(a, "tmr-record 2\nservice=", 21) == 0 && strncmp(a + 21, r.service, strlen(r.service)) == 0);
    }

    /* The newer copy wins, whichever of the two it is; one valid copy is taken; none is no record. */
    for (unsigned i = 0; i < 200; i++) {
        snprintf(t_context, sizeof t_context, "pair %u", i);
        older = sample(i);
        newer = sample(i + 7u);
        newer.seq = older.seq + 1u + i % 3u;
        (void)tk_record_encode(&older, a);
        (void)tk_record_encode(&newer, b);
        T_CHECK(tk_record_pick(a, b, &got) == 1 && same(&got, &newer));
        T_CHECK(tk_record_pick(b, a, &got) == 0 && same(&got, &newer));
        memset(t, 0, sizeof t);
        T_CHECK(tk_record_pick(a, t, &got) == 0 && same(&got, &older));
        T_CHECK(tk_record_pick(t, a, &got) == 1 && same(&got, &older));
        T_CHECK(tk_record_pick(t, t, &got) == -1 && got.phase == TK_NONE);
    }

    /* A torn copy: any one byte changed, or the copy cut off anywhere, is not a record; the other copy is taken. */
    older = sample(1);
    newer = sample(2);
    newer.seq = older.seq + 1u;
    (void)tk_record_encode(&older, a);
    (void)tk_record_encode(&newer, b);
    for (size_t i = 0; i < strlen(b); i++) {
        for (unsigned bit = 0; bit < 8; bit++) {
            snprintf(t_context, sizeof t_context, "byte %zu bit %u flipped", i, bit);
            memcpy(t, b, sizeof t);
            t[i] = (char)(t[i] ^ (char)(1u << bit));
            T_CHECK(!tk_record_decode(t, &got));
            T_CHECK(tk_record_pick(a, t, &got) == 0 && same(&got, &older));
        }
    }
    for (size_t cut = 0; cut < strlen(b); cut++) {
        snprintf(t_context, sizeof t_context, "cut after %zu bytes", cut);
        memset(t, 0, sizeof t);
        memcpy(t, b, cut);
        T_CHECK(!tk_record_decode(t, &got));
        /* A write that stopped half way over the older copy: the start of the new text, the rest of the old. */
        memcpy(t, a, sizeof t);
        memcpy(t, b, cut);
        if (memcmp(t, a, sizeof t) != 0 && memcmp(t, b, sizeof t) != 0) {
            T_CHECK(!tk_record_decode(t, &got));
        }
    }
    /* Bytes after the text are part of the copy too. */
    memcpy(t, b, sizeof t);
    t[TK_RECORD_COPY - 1u] = 'x';
    T_CHECK(!tk_record_decode(t, &got));

    /* Not a record. */
    t_context[0] = '\0';
    memset(t, 0, sizeof t);
    T_CHECK(!tk_record_decode(t, &got));
    memset(t, 'A', sizeof t);
    T_CHECK(!tk_record_decode(t, &got));
    memset(t, 0, sizeof t);
    snprintf(t, sizeof t, "phase=SERVING\nstarts=0\n");
    T_CHECK(!tk_record_decode(t, &got));
    /* A record whose text says a phase that does not exist, with a checksum that holds, is not taken either:
     * made by encoding and then putting the word in, which breaks the sum, so the sum is what refuses it. */
    (void)tk_record_encode(&older, t);
    T_CHECK(strstr(t, "phase=") != NULL);
    if (strstr(t, "phase=") != NULL) {
        memcpy(strstr(t, "phase=") + 6, "X", 1);
    }
    T_CHECK(!tk_record_decode(t, &got));

    /* A reason with a blank or a line feed in it cannot make a second line. */
    r = sample(3);
    snprintf(r.reason, sizeof r.reason, "two words\nphase=ENDED");
    (void)tk_record_encode(&r, a);
    T_CHECK(tk_record_decode(a, &got) && got.phase == r.phase && strcmp(got.reason, "two_words_phase_ENDED") == 0);

    /* The record names its service (review, finding 4). One that names none, or a name that could not be read
     * back as it was written, is not written at all. */
    t_context[0] = '\0';
    T_CHECK(tk_service_ok("counter") && tk_service_ok("a/b-c_d.9") && !tk_service_ok("") && !tk_service_ok("two words")
            && !tk_service_ok("line\nfeed") && !tk_service_ok("a=b"));
    r = sample(4);
    memset(r.service, 'x', sizeof r.service - 1u);
    r.service[sizeof r.service - 1u] = '\0';
    T_CHECK(tk_service_ok(r.service)); /* 96 characters: the longest */
    T_CHECK(tk_record_encode(&r, a) > 0 && tk_record_decode(a, &got) && same(&r, &got));
    memset(r.service, 'x', sizeof r.service); /* no end: not a name */
    T_CHECK(tk_record_encode(&r, a) == 0 && !tk_record_decode(a, &got));
    r = sample(5);
    r.service[0] = '\0';
    T_CHECK(tk_record_encode(&r, a) == 0 && !tk_record_decode(a, &got));
    snprintf(r.service, sizeof r.service, "counter\nphase=ENDED");
    T_CHECK(tk_record_encode(&r, a) == 0 && !tk_record_decode(a, &got));
    /* A record in the form before the service was named in it is no record. */
    r = sample(6);
    (void)tk_record_encode(&r, a);
    T_CHECK(tk_record_decode(a, &got));
    memcpy(a, "tmr-record 1", 12);
    T_CHECK(!tk_record_decode(a, &got));

    return t_report("test_record");
}
