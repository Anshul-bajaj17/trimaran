/* The record of a proxy that runs with -k: one copy as text, and which of two copies counts. record.h. */
#include "record.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "digest.h"

static const char *const phase_names[TK_PHASE_COUNT] = { "NONE", "FORMING", "SERVING", "TAKEOVER", "SAFE_STOP", "ENDED" };

const char *tk_phase_name(tk_phase_t phase)
{
    return (unsigned)phase < TK_PHASE_COUNT ? phase_names[phase] : "?";
}

bool tk_service_ok(const char *service)
{
    size_t n = 0;

    for (; service[n] != '\0'; n++) {
        char c = service[n];

        if (n + 1u >= TK_SERVICE_MAX
            || !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '/'
                 || c == '-')) {
            return false;
        }
    }
    return n > 0;
}

size_t tk_record_encode(const tk_record_t *rec, char buf[TK_RECORD_COPY])
{
    char reason[TK_REASON_MAX];
    size_t n = 0;
    int len;

    /* The reason is one word: whatever else it holds is written as '_'. */
    for (size_t i = 0; i + 1 < sizeof reason && rec->reason[i] != '\0'; i++) {
        char c = rec->reason[i];

        reason[n++] = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ? c : '_';
    }
    reason[n] = '\0';
    memset(buf, 0, TK_RECORD_COPY);
    if (memchr(rec->service, '\0', sizeof rec->service) == NULL || !tk_service_ok(rec->service)) {
        return 0; /* a record that names no group is not written */
    }
    len = snprintf(buf, TK_RECORD_COPY - 24u,
                   "tmr-record 2\nservice=%s\nseq=%llu\nphase=%s\nreason=%s\nstarts=%u\nowners=%u\ndigest=%016llx\n"
                   "gen=%u,%u,%u\npid=%d,%d,%d\nold_gen=%u,%u,%u\nold_pid=%d,%d,%d\n",
                   rec->service, (unsigned long long)rec->seq, tk_phase_name(rec->phase), reason[0] != '\0' ? reason : "-", rec->starts,
                   rec->owners, (unsigned long long)rec->digest, (unsigned)rec->gen[0], (unsigned)rec->gen[1],
                   (unsigned)rec->gen[2], (int)rec->pid[0], (int)rec->pid[1], (int)rec->pid[2], (unsigned)rec->old_gen[0],
                   (unsigned)rec->old_gen[1], (unsigned)rec->old_gen[2], (int)rec->old_pid[0], (int)rec->old_pid[1],
                   (int)rec->old_pid[2]);
    if (len < 0 || (size_t)len >= TK_RECORD_COPY - 24u) {
        memset(buf, 0, TK_RECORD_COPY); /* cannot happen with the widths above; an empty copy is not a record */
        return 0;
    }
    len += snprintf(buf + len, 24u, "sum=%016llx\n", (unsigned long long)tmr_digest64(buf, (size_t)len));
    return (size_t)len;
}

bool tk_record_decode(const char buf[TK_RECORD_COPY], tk_record_t *rec)
{
    char text[TK_RECORD_COPY + 1u];
    char phase[16];
    char reason[TK_REASON_MAX];
    tk_record_t r;
    unsigned long long seq, digest, sum;
    unsigned g[TK_SLOTS], og[TK_SLOTS];
    int p[TK_SLOTS], op[TK_SLOTS];
    const char *sumline;
    size_t body;
    int used = 0;

    memcpy(text, buf, TK_RECORD_COPY);
    text[TK_RECORD_COPY] = '\0';
    sumline = strstr(text, "\nsum=");
    if (sumline == NULL) {
        return false;
    }
    body = (size_t)(sumline - text) + 1u;
    /* Exactly the sum line and then nothing but zero bytes to the end of the copy. */
    if (sscanf(text + body, "sum=%16llx\n%n", &sum, &used) != 1 || used != 21) {
        return false;
    }
    for (size_t i = body + 21u; i < TK_RECORD_COPY; i++) {
        if (buf[i] != '\0') {
            return false;
        }
    }
    if (tmr_digest64(text, body) != sum) {
        return false;
    }
    memset(&r, 0, sizeof r);
    used = 0;
    if (sscanf(text,
               "tmr-record 2\nservice=%96[A-Za-z0-9._/-]\nseq=%llu\nphase=%15[A-Z_]\nreason=%39[A-Za-z0-9_-]\nstarts=%u\nowners=%u\ndigest=%16llx\n"
               "gen=%u,%u,%u\npid=%d,%d,%d\nold_gen=%u,%u,%u\nold_pid=%d,%d,%d\n%n",
               r.service, &seq, phase, reason, &r.starts, &r.owners, &digest, &g[0], &g[1], &g[2], &p[0], &p[1], &p[2], &og[0], &og[1],
               &og[2], &op[0], &op[1], &op[2], &used) != 19
        || (size_t)used != body) {
        return false;
    }
    r.phase = TK_PHASE_COUNT;
    for (unsigned i = 1; i < TK_PHASE_COUNT; i++) {
        if (strcmp(phase, phase_names[i]) == 0) {
            r.phase = (tk_phase_t)i;
        }
    }
    if (r.phase == TK_PHASE_COUNT) {
        return false;
    }
    r.seq = seq;
    r.digest = digest;
    if (strcmp(reason, "-") != 0) {
        snprintf(r.reason, sizeof r.reason, "%s", reason);
    }
    for (int i = 0; i < TK_SLOTS; i++) {
        if (p[i] < 0 || op[i] < 0) {
            return false;
        }
        r.gen[i] = g[i];
        r.pid[i] = p[i];
        r.old_gen[i] = og[i];
        r.old_pid[i] = op[i];
    }
    /* A copy is valid only in the one form this file writes: read back and written again it is the same 512 bytes. */
    {
        char again[TK_RECORD_COPY];

        (void)tk_record_encode(&r, again);
        if (memcmp(again, buf, TK_RECORD_COPY) != 0) {
            return false;
        }
    }
    *rec = r;
    return true;
}

int tk_record_pick(const char a[TK_RECORD_COPY], const char b[TK_RECORD_COPY], tk_record_t *rec)
{
    tk_record_t ra, rb;
    bool va = tk_record_decode(a, &ra);
    bool vb = tk_record_decode(b, &rb);

    if (va && (!vb || ra.seq >= rb.seq)) {
        *rec = ra;
        return 0;
    }
    if (vb) {
        *rec = rb;
        return 1;
    }
    memset(rec, 0, sizeof *rec);
    rec->phase = TK_NONE;
    return -1;
}
