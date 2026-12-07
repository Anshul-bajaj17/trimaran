/* viewer_feed: the stream a dash writes for the graphical viewer. viewer_feed.h says what is in it. */
#include "viewer_feed.h"

#include <errno.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

const char *const vf_attr_name[] = { "plain", "bold", "green", "yellow", "red", "caption", "cyan", "dim", "alarm" };
#define NATTR ((int)(sizeof vf_attr_name / sizeof vf_attr_name[0]))

static FILE *out;
static int to_buffer;
static char last[262144];

/* ---- JSON text ----------------------------------------------------------- */

typedef struct {
    char  *b;
    size_t n, cap;
    int    first; /* no member written yet at the current level */
} jbuf_t;

static char line_mem[262144], nums_mem[8192];
static jbuf_t jl = { line_mem, 0, sizeof line_mem, 1 };
static jbuf_t jn = { nums_mem, 0, sizeof nums_mem, 1 };

static void j_raw(jbuf_t *j, const char *s)
{
    size_t k = strlen(s);

    if (j->n + k + 1 < j->cap) {
        memcpy(j->b + j->n, s, k);
        j->n += k;
        j->b[j->n] = '\0';
    }
}

static void j_fmt(jbuf_t *j, const char *fmt, ...)
{
    char t[512];
    va_list ap;

    va_start(ap, fmt);
    (void)vsnprintf(t, sizeof t, fmt, ap);
    va_end(ap);
    j_raw(j, t);
}

static void j_str(jbuf_t *j, const char *s)
{
    char t[8];

    j_raw(j, "\"");
    for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
        if (*p == '"' || *p == '\\') {
            t[0] = '\\';
            t[1] = (char)*p;
            t[2] = '\0';
        } else if (*p < 0x20 || *p >= 0x7f) {
            (void)snprintf(t, sizeof t, "\\u%04x", (unsigned)*p);
        } else {
            t[0] = (char)*p;
            t[1] = '\0';
        }
        j_raw(j, t);
    }
    j_raw(j, "\"");
}

/* A member's key, with the comma before it if it is not the first. */
static void j_key(jbuf_t *j, const char *k)
{
    if (!j->first) {
        j_raw(j, ",");
    }
    j->first = 0;
    if (k != NULL) {
        j_str(j, k);
        j_raw(j, ":");
    }
}

static void j_open(jbuf_t *j, const char *k, const char *brace)
{
    j_key(j, k);
    j_raw(j, brace);
    j->first = 1;
}

static void j_close(jbuf_t *j, const char *brace)
{
    j_raw(j, brace);
    j->first = 0;
}

static void kstr(jbuf_t *j, const char *k, const char *v)
{
    j_key(j, k);
    j_str(j, v);
}

static void kint(jbuf_t *j, const char *k, long long v)
{
    j_key(j, k);
    j_fmt(j, "%lld", v);
}

static void j_begin(void)
{
    jl.n = 0;
    jl.b[0] = '\0';
    jl.first = 1;
    j_raw(&jl, "{");
}

static void j_emit(void)
{
    j_raw(&jl, "}");
    snprintf(last, sizeof last, "%s", jl.b);
    if (!to_buffer && out != NULL) {
        fputs(jl.b, out);
        fputc('\n', out);
        fflush(out);
    }
}

/* ---- What is known ------------------------------------------------------- */

static char demo_name[16] = "lander";

typedef struct {
    char     mode[24];
    char     state[3][24];
    unsigned gen[3];
    char     step[24];
    unsigned long scrubs_completed, scrub_every;
    int      ok;
} status_t;
static status_t st_cur, st_prev, st_read;

enum { A_NONE, A_ASKED, A_SUSPECT, A_OUTVOTED, A_LATE, A_CRASHED, A_NOMAJORITY };
static const char *const ans_name[] = { "none", "asked", "suspect", "outvoted", "late", "crashed", "nomajority" };

#define REQS 8
typedef struct {
    int      used;
    uint32_t tick;
    int      result; /* 0 pending, 1 answered, 2 refused */
    int      nomajority;
    struct {
        int      state;
        unsigned gen;
    } a[3];
} req_t;
static req_t req[REQS];
static uint32_t newest_tick;

static struct {
    int      seen;
    int      slot;   /* the replica being given the state */
    unsigned gen;
    char     step[16];
    int      donor[2];
    long     dbytes[2];
    char     ddigest[2][24];
    long     nbytes;
    char     ndigest[24];
    char     kind[48];
} rs;

static struct {
    unsigned long last_done;
    char     last[160];
    int      found;
    unsigned long seq;
    int      slot, a, b;
    char     odd[24], pair[24];
} sc;

static int healthy(const status_t *s, int slot)
{
    return s->ok && (strcmp(s->state[slot], "HEALTHY") == 0 || strcmp(s->state[slot], "SUSPECT") == 0);
}

static req_t *find_req(uint32_t tick, int create)
{
    req_t *oldest = &req[0];

    for (int i = 0; i < REQS; i++) {
        if (req[i].used && req[i].tick == tick) {
            return &req[i];
        }
    }
    if (!create || (newest_tick > 0 && tick + REQS <= newest_tick)) {
        return NULL;
    }
    for (int i = 0; i < REQS; i++) {
        if (!req[i].used) {
            oldest = &req[i];
            break;
        }
        if (req[i].tick < oldest->tick) {
            oldest = &req[i];
        }
    }
    memset(oldest, 0, sizeof *oldest);
    oldest->used = 1;
    oldest->tick = tick;
    for (int s = 0; s < 3; s++) {
        /* The request went to the replicas that were voting at the read before it was seen and at the
         * read after; a replica whose state changed between the two is left out (viewer_feed.h). */
        oldest->a[s].state = healthy(&st_cur, s) && healthy(&st_prev, s) && st_cur.gen[s] == st_prev.gen[s]
                                 ? A_ASKED
                                 : A_NONE;
        oldest->a[s].gen = st_cur.gen[s];
    }
    if (tick > newest_tick) {
        newest_tick = tick;
    }
    return oldest;
}

/* ---- The interface --------------------------------------------------------- */

int vf_open(const char *path)
{
    if (strcmp(path, "-") == 0) {
        out = stdout;
        return 0;
    }
    out = fopen(path, "a");
    return out == NULL ? -1 : 0;
}

int vf_on(void)
{
    return out != NULL || to_buffer;
}

void vf_use_buffer(int on)
{
    to_buffer = on;
}

const char *vf_last_line(void)
{
    return last;
}

void vf_reset(void)
{
    memset(req, 0, sizeof req);
    memset(&rs, 0, sizeof rs);
    rs.donor[0] = rs.donor[1] = -1;
    memset(&sc, 0, sizeof sc);
    memset(&st_cur, 0, sizeof st_cur);
    memset(&st_prev, 0, sizeof st_prev);
    memset(&st_read, 0, sizeof st_read);
    newest_tick = 0;
}

void vf_setup(const char *demo)
{
    snprintf(demo_name, sizeof demo_name, "%s", demo);
    vf_reset();
}

void vf_scene(int scene, int of, unsigned long seed, const char *caption, const char *title)
{
    if (!vf_on()) {
        return;
    }
    j_begin();
    kstr(&jl, "t", "scene");
    kstr(&jl, "demo", demo_name);
    kint(&jl, "scene", scene);
    kint(&jl, "of", of);
    kint(&jl, "seed", (long long)seed);
    kstr(&jl, "caption", caption);
    kstr(&jl, "title", title != NULL ? title : "");
    j_emit();
}

static const char *attr_name(int a)
{
    return a >= 0 && a < NATTR ? vf_attr_name[a] : "plain";
}

static char ev_type[64];
static int ev_slot = -1;
static long ev_tick = -1;

void vf_event_type(const char *type, int slot, long tick)
{
    snprintf(ev_type, sizeof ev_type, "%s", type);
    ev_slot = slot;
    ev_tick = tick;
}

void vf_event(const char *text, int attr)
{
    if (vf_on()) {
        j_begin();
        kstr(&jl, "t", "event");
        kstr(&jl, "text", text);
        kstr(&jl, "attr", attr_name(attr));
        if (ev_type[0] != '\0') {
            kstr(&jl, "type", ev_type);
            if (ev_slot >= 0) {
                kint(&jl, "slot", ev_slot);
            }
            if (ev_tick >= 0) {
                kint(&jl, "tick", ev_tick);
            }
        }
        j_emit();
    }
    ev_type[0] = '\0';
    ev_slot = -1;
    ev_tick = -1;
}

void vf_status_line(const char *line)
{
    int slot;
    char key[16], value[24];

    if (sscanf(line, "mode=%23s", st_read.mode) == 1) {
        return;
    }
    if (sscanf(line, "replica.%d.%15[a-z]=%23s", &slot, key, value) == 3 && slot >= 0 && slot < 3) {
        if (strcmp(key, "state") == 0) {
            snprintf(st_read.state[slot], sizeof st_read.state[slot], "%s", value);
        } else if (strcmp(key, "gen") == 0) {
            st_read.gen[slot] = (unsigned)strtoul(value, NULL, 10);
        }
        return;
    }
    (void)(sscanf(line, "resync_step=%23s", st_read.step) == 1
           || sscanf(line, "scrubs_completed=%lu", &st_read.scrubs_completed) == 1
           || sscanf(line, "scrub_every=%lu", &st_read.scrub_every) == 1);
}

void vf_status_done(void)
{
    st_read.ok = 1;
    st_prev = st_cur;
    st_cur = st_read;
    memset(&st_read, 0, sizeof st_read);
    if (st_cur.scrubs_completed > sc.last_done) {
        if (!sc.found || sc.seq == 0) {
            /* A scrub that ended with the digests compared and wrote no line found three equal states (the
             * proxy logs only a scrub that found something: PLAN.md 3.5). */
            snprintf(sc.last, sizeof sc.last, "scrub %lu: the three replicas' state digests were equal",
                     st_cur.scrubs_completed);
        }
        sc.last_done = st_cur.scrubs_completed;
    }
}

int vf_proxy_line(const char *line)
{
    int slot, a, b;
    unsigned gen;
    unsigned long seq;
    long bytes, ab, bb;
    char kind[48], d[24], ad[24], bd[24];
    req_t *r;

    if (strncmp(line, "tmr_proxy: ", 11) != 0) {
        return 0;
    }
    line += 11;
    if (sscanf(line, "suspect: slot=%d gen=%u seq=%lu", &slot, &gen, &seq) == 3 && slot >= 0 && slot < 3) {
        if ((r = find_req((uint32_t)seq, 1)) != NULL) {
            r->a[slot].state = A_SUSPECT;
        }
        return 1;
    }
    if (sscanf(line, "cleared: slot=%d gen=%u seq=%lu", &slot, &gen, &seq) == 3 && slot >= 0 && slot < 3) {
        if ((r = find_req((uint32_t)seq, 1)) != NULL && r->a[slot].state == A_SUSPECT) {
            r->a[slot].state = A_ASKED;
        }
        return 1;
    }
    if (sscanf(line, "fault: slot=%d gen=%u pid=%*d kind=%47[^ ]", &slot, &gen, kind) == 3 && slot >= 0 && slot < 3
        && strstr(line, " seq=") != NULL && sscanf(strstr(line, " seq="), " seq=%lu", &seq) == 1) {
        if (strncmp(kind, "scrub", 5) == 0 || strncmp(kind, "digest", 6) == 0) {
            return 1; /* taken out by a scrub, not at a request: the scrub's own line says what it found */
        }
        if ((r = find_req((uint32_t)seq, 1)) != NULL) {
            r->a[slot].state = strncmp(kind, "mismatch", 8) == 0      ? A_OUTVOTED
                               : strncmp(kind, "no_majority", 11) == 0 ? A_NOMAJORITY
                               : strncmp(kind, "timeout", 7) == 0      ? A_LATE
                                                                       : A_CRASHED;
            r->a[slot].gen = gen;
        }
        return 1;
    }
    if (sscanf(line, "no majority: seq=%lu", &seq) == 1) {
        if ((r = find_req((uint32_t)seq, 1)) != NULL) {
            r->nomajority = 1;
            r->result = 2;
        }
        return 1;
    }
    if (sscanf(line, "resync: slot=%d gen=%u step=drain", &slot, &gen) == 2 && strstr(line, "step=drain") != NULL) {
        memset(&rs, 0, sizeof rs);
        rs.seen = 1;
        rs.slot = slot;
        rs.gen = gen;
        rs.donor[0] = rs.donor[1] = -1;
        snprintf(rs.step, sizeof rs.step, "drain");
        return 1;
    }
    if (sscanf(line, "resync: slot=%d gen=%u step=snapshot from slots %d and %d", &slot, &gen, &a, &b) == 4) {
        rs.seen = 1;
        rs.slot = slot;
        rs.gen = gen;
        rs.donor[0] = a;
        rs.donor[1] = b;
        snprintf(rs.step, sizeof rs.step, "snapshot");
        return 1;
    }
    if (sscanf(line, "resync: slot=%d gen=%u step=install bytes=%ld digest=%23s from slot=%d bytes=%ld digest=%23s and slot=%d "
                     "bytes=%ld digest=%23s",
               &slot, &gen, &bytes, d, &a, &ab, ad, &b, &bb, bd) == 10) {
        rs.seen = 1;
        rs.slot = slot;
        rs.gen = gen;
        rs.donor[0] = a;
        rs.donor[1] = b;
        rs.dbytes[0] = ab;
        rs.dbytes[1] = bb;
        snprintf(rs.ddigest[0], sizeof rs.ddigest[0], "%s", ad);
        snprintf(rs.ddigest[1], sizeof rs.ddigest[1], "%s", bd);
        rs.nbytes = bytes;
        snprintf(rs.step, sizeof rs.step, "install");
        return 1;
    }
    if (sscanf(line, "resync: slot=%d gen=%u step=verify", &slot, &gen) == 2 && strstr(line, "step=verify") != NULL) {
        snprintf(rs.step, sizeof rs.step, "verify");
        return 1;
    }
    if (sscanf(line, "resync completed: slot=%d gen=%u bytes=%ld digest=%23s", &slot, &gen, &bytes, d) == 4) {
        rs.seen = 1;
        rs.slot = slot;
        rs.gen = gen;
        rs.nbytes = bytes;
        snprintf(rs.ndigest, sizeof rs.ndigest, "%s", d);
        snprintf(rs.step, sizeof rs.step, "completed");
        return 1;
    }
    if (sscanf(line, "resync aborted: slot=%d gen=%u step=%*s kind=%47s", &slot, &gen, kind) == 3) {
        rs.seen = 1;
        rs.slot = slot;
        rs.gen = gen;
        snprintf(rs.kind, sizeof rs.kind, "%s", kind);
        snprintf(rs.step, sizeof rs.step, "aborted");
        return 1;
    }
    if (sscanf(line, "scrub: seq=%lu slot=%d holds digest=%23[0-9a-f]; slots %d and %d hold digest=%23[0-9a-f]", &seq, &slot,
               d, &a, &b, ad) == 6) {
        sc.found = 1;
        sc.seq = seq;
        sc.slot = slot;
        sc.a = a;
        sc.b = b;
        snprintf(sc.odd, sizeof sc.odd, "%s", d);
        snprintf(sc.pair, sizeof sc.pair, "%s", ad);
        snprintf(sc.last, sizeof sc.last, "scrub at request %lu: r%d's state digest %.8s differs from r%d and r%d, %.8s",
                 seq, slot, d, a, b, ad);
        return 1;
    }
    if (strncmp(line, "scrub", 5) == 0) {
        /* Any other line of a scrub: aborted, a mismatch between two, no two equal, or an error. */
        snprintf(sc.last, sizeof sc.last, "%.150s", line);
        return 1;
    }
    return 0;
}

void vf_client_tick(uint32_t tick, int answered)
{
    req_t *r = find_req(tick, 1);

    if (r != NULL && r->result == 0) {
        r->result = answered ? 1 : 2;
    }
}

/* ---- Frames -------------------------------------------------------------- */

void vf_frame_begin(const char *why, int side, uint32_t tick, uint64_t ms)
{
    static unsigned long frame_no;

    j_begin();
    kstr(&jl, "t", "frame");
    kstr(&jl, "why", why);
    kint(&jl, "n", (long long)++frame_no);
    kint(&jl, "ms", (long long)ms);
    kint(&jl, "side", side);
    kint(&jl, "tick", tick);
    j_open(&jl, "texts", "{");
    jn.n = 0;
    jn.b[0] = '\0';
    jn.first = 1;
}

void vf_text(const char *key, const char *text, int attr)
{
    if (!vf_on()) {
        return;
    }
    j_open(&jl, key, "[");
    j_key(&jl, NULL);
    j_str(&jl, text);
    j_key(&jl, NULL);
    j_str(&jl, attr_name(attr));
    j_close(&jl, "]");
}

void vf_num(const char *key, long long v)
{
    kint(&jn, key, v);
}

static void events_out(char events[][100], const int *attr, int n)
{
    j_close(&jl, "}"); /* texts */
    j_key(&jl, "nums");
    j_raw(&jl, "{");
    j_raw(&jl, jn.b);
    j_close(&jl, "}");
    j_open(&jl, "events", "[");
    for (int i = 0; i < n; i++) {
        j_open(&jl, NULL, "[");
        j_key(&jl, NULL);
        j_str(&jl, events[i]);
        j_key(&jl, NULL);
        j_str(&jl, attr_name(attr[i]));
        j_close(&jl, "]");
    }
    j_close(&jl, "]");
}

static void votes(void)
{
    int order[REQS], n = 0;

    for (int i = 0; i < REQS; i++) {
        if (req[i].used) {
            order[n++] = i;
        }
    }
    for (int i = 1; i < n; i++) {
        for (int k = i; k > 0 && req[order[k]].tick < req[order[k - 1]].tick; k--) {
            int t = order[k];

            order[k] = order[k - 1];
            order[k - 1] = t;
        }
    }
    j_open(&jl, "votes", "[");
    for (int i = n > 6 ? n - 6 : 0; i < n; i++) {
        const req_t *r = &req[order[i]];

        j_open(&jl, NULL, "{");
        kint(&jl, "seq", r->tick);
        kstr(&jl, "result", r->result == 0 ? "pending" : r->result == 1 ? "answered" : "refused");
        kint(&jl, "no_majority", r->nomajority);
        j_open(&jl, "ans", "[");
        for (int s = 0; s < 3; s++) {
            j_open(&jl, NULL, "{");
            kint(&jl, "slot", s);
            kint(&jl, "gen", r->a[s].gen);
            kstr(&jl, "state", ans_name[r->a[s].state]);
            j_close(&jl, "}");
        }
        j_close(&jl, "]");
        j_close(&jl, "}");
    }
    j_close(&jl, "]");
}

void vf_frame_end(char events[][100], const int *attr, int n)
{
    char t[24];

    events_out(events, attr, n);
    votes();
    j_open(&jl, "group", "{");
    kstr(&jl, "mode", st_cur.ok ? st_cur.mode : "");
    kstr(&jl, "step", st_cur.ok ? st_cur.step : "");
    j_close(&jl, "}");
    j_key(&jl, "resync");
    if (rs.seen) {
        j_raw(&jl, "{");
        jl.first = 1;
        kint(&jl, "slot", rs.slot);
        kint(&jl, "gen", rs.gen);
        kstr(&jl, "step", rs.step);
        j_open(&jl, "donors", "[");
        for (int i = 0; i < 2; i++) {
            if (rs.donor[i] < 0) {
                continue;
            }
            j_open(&jl, NULL, "{");
            kint(&jl, "slot", rs.donor[i]);
            kint(&jl, "bytes", rs.dbytes[i]);
            snprintf(t, sizeof t, "%.8s", rs.ddigest[i]);
            kstr(&jl, "digest", t);
            j_close(&jl, "}");
        }
        j_close(&jl, "]");
        kint(&jl, "bytes", rs.nbytes);
        snprintf(t, sizeof t, "%.8s", rs.ndigest);
        kstr(&jl, "digest", t);
        kstr(&jl, "kind", rs.kind);
        j_close(&jl, "}");
    } else {
        j_raw(&jl, "null");
    }
    j_open(&jl, "scrub", "{");
    kint(&jl, "every", (long long)st_cur.scrub_every);
    kint(&jl, "done", (long long)st_cur.scrubs_completed);
    kstr(&jl, "last", sc.last);
    kint(&jl, "found", sc.found);
    if (sc.found) {
        kint(&jl, "seq", (long long)sc.seq);
        kint(&jl, "slot", sc.slot);
        kint(&jl, "a", sc.a);
        kint(&jl, "b", sc.b);
        snprintf(t, sizeof t, "%.8s", sc.odd);
        kstr(&jl, "odd", t);
        snprintf(t, sizeof t, "%.8s", sc.pair);
        kstr(&jl, "pair", t);
    }
    j_close(&jl, "}");
    j_emit();
}
