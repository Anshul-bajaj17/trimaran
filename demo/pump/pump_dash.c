/*
 * pump_dash [-c <caption>] [-s <status file>] [-P <proxy log>] [-B <service log>] [-H <ms>]
 *           [-j <stream file>|-] [-k <scene>:<of>:<seed>] [-T <title>]
 *
 * The screen of the infusion pump simulation, on the QNX target: two pumps
 * side by side, the protected group, what happened to it, and the counters.
 * PLAN.md 6.8. A simulation: not a medical device. Drawn by the same rules as
 * the lander's dash: the outcome in a word and a colour under each pump, one
 * plain line under it for what went wrong, the seed on the caption bar. ANSI
 * escape sequences only. The picture is 100 columns by 34 rows; the terminal
 * is cleared when the program starts, which is at the start of each scene,
 * and in a taller window the rows below the picture are kept empty.
 *
 * On the left the comparison pump: one dose_svc, restarted if it dies
 * (demo/restarter.c). On the right the protected pump: tmr_proxy in front of three
 * replicas.
 *
 * Where each thing on the screen comes from:
 *   the pumps      telemetry, one message per tick from each pump_sim, sent
 *                  to the name "pump_dash" and answered at once: the true
 *                  volume, the rate, the client's counts, the outcome
 *   the group      the proxy's status device (-s)
 *   the events     the proxy's log (-P), read as it grows; the replicas'
 *                  lines are in it too
 *   faults injected  the lines in which a service says it has taken a fault
 *   the service    on the left, from its log (-B): each start (every one
 *                  after the first is a restart) with the count of
 *                  the volume delivered that the service starts with
 *   the outcome    by the limits of pump.h (pump_outcome()): DELIVERED AS
 *                  PRESCRIBED in green, STOPPED WITH ALARM in yellow,
 *                  UNDER-INFUSION in red, OVER-INFUSION in white on red;
 *                  under it one plain line with the numbers ("ran at 3.0
 *                  times the prescribed rate", "gave 115.5 mL of 50.0 mL
 *                  prescribed"), and under that what went wrong
 *   too much       a pump that has passed the over-infusion limit runs on
 *                  until its service stops it; the volume given is the true
 *                  one, in red. If the simulation ended the run at its cap,
 *                  three times the prescription, the pump's row says so
 *   a pump that    its bar is red from the tick it ran faster than the limit
 *   ran too fast   of pump.h, and when it has stopped the rate row keeps the
 *                  highest rate it ran, in red ("peak 137.2 mL/h"): a pump
 *                  that gave the right volume at three times the rate must
 *                  not end on a picture that looks like a success
 *   the scrub      when the group is scrubbed (-s), its setting and the
 *                  scrubs completed, from the status device
 *   the proxy      above the group, in every scene (decision 52, item b;
 *                  PLAN.md 6.17.8): RUNNING while its status device can be
 *                  read, NOT RUNNING while it cannot. No scene of the pump
 *                  kills the proxy or starts it again
 * Nothing on the screen is a time: counts and simulation values.
 *
 * -j  also write the stream of the graphical viewer (viewer/, PLAN.md 6.11)
 *     to this file, appended to: every text this screen draws, with its
 *     colour, once a tick of either pump and once for each event
 *     (demo/viewer_feed.h). With "-" the stream goes to standard output and
 *     no picture is drawn. -k names the scene for the stream.
 *
 * It ends when both pumps have stopped and -H milliseconds (default 3000)
 * have passed, or when it is killed.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "pump.h"
#include "viewer_feed.h"

#define ROWS 34
#define COLS 100

enum { A_PLAIN, A_BOLD, A_GREEN, A_YELLOW, A_RED, A_CAPTION, A_CYAN, A_DIM, A_ALARM };

static const char *const sgr[] = {
    "\033[0m",           /* plain */
    "\033[0;1;97m",      /* bold bright white */
    "\033[0;1;92m",      /* bold bright green */
    "\033[0;1;93m",      /* bold bright yellow */
    "\033[0;1;91m",      /* bold bright red */
    "\033[0;1;97;44m",   /* caption: bright white on blue */
    "\033[0;1;96m",      /* bold bright cyan */
    "\033[0;37m",        /* grey */
    "\033[0;1;97;41m",   /* alarm: bright white on red */
};

static char grid[ROWS][COLS];
static unsigned char attr[ROWS][COLS];

/* The rows of the terminal that is drawn on, from the terminal itself (tcgetsize()); 0 if the output is
 * not a terminal or does not say. */
static int term_rows;

static void clear_grid(void)
{
    memset(grid, ' ', sizeof grid);
    memset(attr, A_PLAIN, sizeof attr);
}

static void put(int row, int col, int a, const char *fmt, ...)
{
    char text[COLS + 1];
    va_list ap;

    va_start(ap, fmt);
    (void)vsnprintf(text, sizeof text, fmt, ap);
    va_end(ap);
    for (int i = 0; text[i] != '\0' && col + i < COLS; i++) {
        if (row >= 0 && row < ROWS && col + i >= 0) {
            grid[row][col + i] = text[i];
            attr[row][col + i] = (unsigned char)a;
        }
    }
}

/* put(), and the same text with its colour into the viewer's frame under a key (viewer_feed.h). */
static void putk(const char *key, int row, int col, int a, const char *fmt, ...)
{
    char text[COLS + 1];
    va_list ap;

    va_start(ap, fmt);
    (void)vsnprintf(text, sizeof text, fmt, ap);
    va_end(ap);
    put(row, col, a, "%s", text);
    vf_text(key, text, a);
}

static void fill(int row, int col, int n, int a, char c)
{
    for (int i = 0; i < n && col + i < COLS; i++) {
        grid[row][col + i] = c;
        attr[row][col + i] = (unsigned char)a;
    }
}

static void show(void)
{
    static char out[ROWS * COLS * 12 + 64];
    size_t n = 0;
    int cur = -1;

    n += (size_t)snprintf(out + n, sizeof out - n, "\033[H");
    for (int r = 0; r < ROWS; r++) {
        for (int c = 0; c < COLS; c++) {
            if (attr[r][c] != cur) {
                cur = attr[r][c];
                n += (size_t)snprintf(out + n, sizeof out - n, "%s", sgr[cur]);
            }
            out[n++] = grid[r][c];
        }
        cur = -1;
        n += (size_t)snprintf(out + n, sizeof out - n, "\033[0m%s", r + 1 < ROWS ? "\r\n" : "");
    }
    if (term_rows > ROWS) {
        /* A window taller than the picture. The picture is its top ROWS rows; whatever stands below them,
         * from before the demo or written since by anything that is not this program, is erased with every
         * picture: the cursor goes to the first row below, and the display is erased from there to its end. */
        n += (size_t)snprintf(out + n, sizeof out - n, "\033[%d;1H\033[J", ROWS + 1);
    }
    (void)write(STDOUT_FILENO, out, n);
}

/* ---- What is known ------------------------------------------------------- */

static struct {
    int         seen;
    pdash_msg_t m;
} pump[2];

static struct {
    char     mode[24];
    char     state[3][24];
    unsigned gen[3];
    unsigned long faults_masked, restarts, resyncs_completed, scrub_every, scrubs_completed;
    int      ok;
} grp;

#define EVENTS 4
static char events[EVENTS][COLS];
static int  event_attr[EVENTS];
static unsigned long injected[2];
static unsigned long svc_starts;  /* times the single service registered its name: the first start, and its restarts */
static long svc_count_ul = -1;    /* the count of the volume delivered the service last started with */
static char bare_state[24] = "STARTING";

static void event(int a, const char *fmt, ...)
{
    va_list ap;

    memmove(events[0], events[1], sizeof events[0] * (EVENTS - 1));
    memmove(&event_attr[0], &event_attr[1], sizeof event_attr[0] * (EVENTS - 1));
    va_start(ap, fmt);
    (void)vsnprintf(events[EVENTS - 1], sizeof events[0], fmt, ap);
    va_end(ap);
    event_attr[EVENTS - 1] = a;
    vf_event(events[EVENTS - 1], a);
}

/* The type of a proxy's fault line, for the viewer: "out." and the kind, up to any "(". */
static void out_type(const char *kind, int slot)
{
    char t[64];

    snprintf(t, sizeof t, "out.%.*s", (int)strcspn(kind, "("), kind);
    vf_event_type(t, slot, -1);
}

static void read_status(const char *path)
{
    char buf[4096];
    char *line;
    char *save = NULL;
    ssize_t n;
    int fd = open(path, O_RDONLY);

    grp.ok = 0;
    if (fd == -1) {
        return;
    }
    n = read(fd, buf, sizeof buf - 1);
    (void)close(fd);
    if (n <= 0) {
        return;
    }
    buf[n] = '\0';
    for (line = strtok_r(buf, "\n", &save); line != NULL; line = strtok_r(NULL, "\n", &save)) {
        int slot;
        char key[16];
        char value[24];

        vf_status_line(line);
        if (sscanf(line, "mode=%23s", grp.mode) == 1) {
            continue;
        }
        if (sscanf(line, "replica.%d.%15[a-z]=%23s", &slot, key, value) == 3 && slot >= 0 && slot < 3) {
            if (strcmp(key, "state") == 0) {
                snprintf(grp.state[slot], sizeof grp.state[slot], "%s", value);
            } else if (strcmp(key, "gen") == 0) {
                grp.gen[slot] = (unsigned)strtoul(value, NULL, 10);
            }
            continue;
        }
        (void)(sscanf(line, "faults_masked=%lu", &grp.faults_masked) == 1
               || sscanf(line, "restarts=%lu", &grp.restarts) == 1
               || sscanf(line, "resyncs_completed=%lu", &grp.resyncs_completed) == 1
               || sscanf(line, "scrub_every=%lu", &grp.scrub_every) == 1
               || sscanf(line, "scrubs_completed=%lu", &grp.scrubs_completed) == 1);
    }
    grp.ok = 1;
    vf_status_done();
}

static const char *why_text(const char *kind)
{
    if (strncmp(kind, "mismatch", 8) == 0) {
        return "its answer was outvoted";
    }
    if (strncmp(kind, "scrub_digest", 12) == 0) {
        return "a scrub found its state differed from the other two, before any answer was wrong";
    }
    if (strncmp(kind, "timeout", 7) == 0) {
        return "it did not answer in time";
    }
    if (strncmp(kind, "get_state_timeout", 17) == 0) {
        return "it did not give its state in time";
    }
    return "it crashed";
}

/* A volume in microlitres as millilitres with one decimal, rounded. */
static void ml(char *out, size_t size, long ul)
{
    long t = (labs(ul) + 50) / 100;

    snprintf(out, size, "%s%ld.%ld", ul < 0 ? "-" : "", t / 10, t % 10);
}

/* One line of the proxy's log (which carries the replicas' lines too), or of the single service's. */
static void on_line(int which, const char *line)
{
    int slot, a, b;
    unsigned gen;
    long abytes, bbytes, bytes, count;
    char kind[48], ad[24], bd[24], d[24];
    unsigned long tick;

    if (which == 0 && strncmp(line, "dose_svc: ", 10) == 0 && strstr(line, " started pid=") != NULL) {
        svc_starts++;
        if (sscanf(strstr(line, " started pid="), " started pid=%*d delivered_ul=%ld", &count) == 1) {
            svc_count_ul = count;
        }
        snprintf(bare_state, sizeof bare_state, svc_starts > 1 ? "RESTARTED" : "RUNNING");
        return;
    }
    if (strncmp(line, "dose_svc: ", 10) == 0 && strstr(line, " fault seed=") != NULL) {
        injected[which]++;
        if (which == 0) {
            if (strstr(line, "kind=crash") != NULL) {
                snprintf(bare_state, sizeof bare_state, "CRASHED");
            } else if (strstr(line, "kind=hang") != NULL) {
                snprintf(bare_state, sizeof bare_state, "NOT ANSWERING");
            }
        } else if (sscanf(line, "dose_svc: dose.tmr.r%d.g%u fault seed=%*s tick=%lu kind=%47s", &slot, &gen, &tick,
                          kind) == 4) {
            char t[64];

            snprintf(t, sizeof t, "fault.%s", kind);
            vf_event_type(t, slot, (long)tick);
            event(A_RED, "r%d: fault injected at tick %lu: %s", slot, tick,
                  strcmp(kind, "flip") == 0 ? "one bit of its state flipped" : strcmp(kind, "crash") == 0 ? "crash"
                  : strcmp(kind, "hang") == 0 ? "hang" : kind);
        }
        return;
    }
    if (which == 0) {
        return;
    }
    if (sscanf(line, "tmr_proxy: fault: slot=%d gen=%u pid=%*d kind=%47s", &slot, &gen, kind) == 3) {
        out_type(kind, slot);
        if (strncmp(kind, "scrub_digest", 12) == 0) {
            event(A_YELLOW, "r%d out: %s", slot, why_text(kind));
        } else {
            event(strstr(line, "masked=yes") != NULL ? A_YELLOW : A_RED, "r%d out of the vote: %s%s", slot,
                  why_text(kind), strstr(line, "masked=yes") != NULL ? "; the other two agree, the answer stands" : "");
        }
    } else if (sscanf(line, "tmr_proxy: starting: slot=%d gen=%u", &slot, &gen) == 2 && gen > 1) {
        vf_event_type("restarting", slot, -1);
        event(A_YELLOW, "r%d restarting, generation %u", slot, gen);
    } else if (sscanf(line, "tmr_proxy: resync: slot=%d gen=%u step=install bytes=%ld digest=%23s from slot=%d bytes=%ld "
                            "digest=%23s and slot=%d bytes=%ld digest=%23s",
                      &slot, &gen, &bytes, d, &a, &abytes, ad, &b, &bbytes, bd) == 10) {
        vf_event_type("state_checked", slot, -1);
        event(A_CYAN, "r%d state checked: r%d %ld B %.8s = r%d %ld B %.8s", slot, a, abytes, ad, b, bbytes, bd);
    } else if (sscanf(line, "tmr_proxy: resync completed: slot=%d gen=%u bytes=%ld digest=%23s", &slot, &gen, &bytes, d)
               == 4) {
        vf_event_type("rejoined", slot, -1);
        event(A_GREEN, "r%d read back %ld B %.8s, the same: rejoined with the count", slot, bytes, d);
    } else if (sscanf(line, "tmr_proxy: no majority: seq=%lu", &tick) == 1) {
        vf_event_type("no_majority", -1, (long)tick);
        event(A_RED, "tick %lu: no two replicas gave the same answer; the proxy refuses to answer", tick);
    } else if (sscanf(line, "tmr_proxy: resync aborted: slot=%d", &slot) == 1) {
        vf_event_type("resync_aborted", slot, -1);
        event(A_RED, "r%d: copying the state was given up", slot);
    } else if (sscanf(line, "tmr_proxy: start failed: slot=%d gen=%u pid=%*d kind=%47s", &slot, &gen, kind) == 3) {
        vf_event_type("restart_given_up", slot, -1);
        event(A_RED, "r%d generation %u: restart given up%s", slot, gen,
              strcmp(kind, "safe_stop") == 0 ? ", the group is in SAFE_STOP" : "");
    }
}

static void emit(const char *why, int side, uint32_t tick);

/* Reads what a log has gained since the last look, line by line. */
static void tail(int which, const char *path)
{
    static int fd[2] = { -1, -1 };
    static char part[2][512];
    static size_t plen[2];
    char buf[4096];
    ssize_t n;

    if (path == NULL) {
        return;
    }
    if (fd[which] == -1 && (fd[which] = open(path, O_RDONLY)) == -1) {
        return;
    }
    while ((n = read(fd[which], buf, sizeof buf)) > 0) {
        for (ssize_t i = 0; i < n; i++) {
            if (buf[i] == '\n') {
                part[which][plen[which]] = '\0';
                on_line(which, part[which]);
                if (which == 1 && vf_proxy_line(part[which]) && vf_on()) {
                    emit("event", -1, 0); /* a vote, a resync step or a scrub, each in a frame of its own */
                }
                plen[which] = 0;
            } else if (plen[which] < sizeof part[which] - 1) {
                part[which][plen[which]++] = buf[i];
            }
        }
    }
}

static const char *plural(unsigned long n)
{
    return n == 1 ? "" : "s";
}

/* ---- Drawing ------------------------------------------------------------- */

#define BAR_COLS    44 /* the bar spans 0 to 110 % of the prescribed volume, 2.5 % a column */
#define OUTCOME_ROW 17 /* how the infusion ended; under it the numbers, and what went wrong */

/* A rate in microlitres a tick as millilitres an hour with one decimal, rounded. */
static void mlh(char *out, size_t size, long rate_ul)
{
    long t = (rate_ul * 3600 / PUMP_TICK_S + 50) / 100;

    snprintf(out, size, "%ld.%ld", t / 10, t % 10);
}

/* Whether a rate is above the limit of pump.h by which a pump has run too fast. */
static int too_fast(long rate_ul)
{
    return rate_ul * 1000 > (long)PUMP_RX_RATE_UL * (1000 + PUMP_RATE_TOL_PERMILLE);
}

static const char *pump_state(const pdash_msg_t *m)
{
    if (m->alarm_tick != 0) {
        return "STOPPED - ALARM";
    }
    if (m->outcome == PUMP_RUNNING) {
        return m->phase == DOSE_PHASE_RAMP ? "INFUSING, rate rising" : m->phase == DOSE_PHASE_TAPER
                                                                          ? "INFUSING, last of the volume"
                                                                          : "INFUSING";
    }
    /* Not ended by its service or an alarm: by one of the simulation's own two limits (pump.h). */
    if (pump_capped(m->delivered_ul)) {
        return "STOPPED AT THE SIMULATION'S CAP";
    }
    return m->tick >= PUMP_MAX_TICKS ? "STOPPED AT THE TICK LIMIT" : "FINISHED";
}

static void draw_pump(int idx, int col)
{
    const pdash_msg_t *m = &pump[idx].m;
    char v[16], rx[16], r[16], rxr[16], k[24];
    const char *p = idx == 0 ? "l." : "r.";
    long fillc;
    int over;

#define K(name) (snprintf(k, sizeof k, "%s%s", p, name), k)
    if (!pump[idx].seen) {
        putk(K("waiting"), 5, col, A_DIM, "waiting for the pump");
        return;
    }
    ml(v, sizeof v, m->delivered_ul);
    ml(rx, sizeof rx, PUMP_RX_VOLUME_UL);
    put(4, col, A_DIM, "DELIVERED");
    putk(K("delivered"), 4, col + 12, m->delivered_ul > pump_over_infusion_volume_ul() ? A_RED : A_BOLD, "%s mL of %s mL",
         v, rx);
    /* Red from the moment the infusion is an over-infusion by the limits of pump.h: too much, or too fast. */
    over = m->delivered_ul > pump_over_infusion_volume_ul() || too_fast(m->max_rate_ul);
    vf_text(K("bar"), over ? "over" : "ok", over ? A_RED : A_GREEN);
    fillc = (long)m->delivered_ul * 40 / PUMP_RX_VOLUME_UL;
    if (fillc > BAR_COLS) {
        fillc = BAR_COLS;
    }
    /* The bar: 0 to 110 % of the prescribed volume. The column of 100 % shows "|" while it is empty, and the
     * two columns above 105 %, the over-infusion, show "!" in red. The bar itself is green, and red for a
     * pump that has given too much or has run too fast. */
    put(5, col, A_DIM, "[");
    fill(5, col + 1, BAR_COLS, A_DIM, '.');
    fill(5, col + 1 + 40, 1, A_DIM, '|');
    fill(5, col + 1 + 42, 2, A_RED, '!');
    fill(5, col + 1, (int)fillc, over ? A_RED : A_GREEN, '#');
    put(5, col + 1 + BAR_COLS, A_DIM, "]");
    put(6, col + 1, A_DIM, "0");
    put(6, col + 30, A_DIM, "prescribed ^");
    put(6, col + 43, A_RED, "^over");
    put(7, col, A_DIM, "RATE");
    mlh(rxr, sizeof rxr, PUMP_RX_RATE_UL);
    if (m->outcome != PUMP_RUNNING && too_fast(m->max_rate_ul)) {
        /* The pump has stopped, and it ran too fast: the highest rate it ran stays on the screen. */
        mlh(r, sizeof r, m->max_rate_ul);
        putk(K("rate"), 7, col + 12, A_RED, "peak %s mL/h", r);
    } else {
        mlh(r, sizeof r, m->rate_ul);
        putk(K("rate"), 7, col + 12, too_fast(m->rate_ul) ? A_RED : A_BOLD, "%s mL/h", r);
    }
    putk(K("rx_rate"), 7, col + 29, A_DIM, "prescribed %s", rxr);
    put(8, col, A_DIM, "PUMP");
    putk(K("state"), 8, col + 12,
         m->alarm_tick != 0 ? A_YELLOW : m->outcome == PUMP_RUNNING ? A_GREEN : m->outcome == PUMP_OVER_INFUSION ? A_RED
                                                                                                                 : A_BOLD,
         "%s", pump_state(m));
    if (m->alarm_tick != 0) {
        putk(K("state_note"), 9, col + 12, A_YELLOW, "since tick %u", m->alarm_tick);
    } else if (m->outcome != PUMP_RUNNING && pump_capped(m->delivered_ul)) {
        putk(K("state_note"), 9, col + 12, A_RED, "%d times the prescription, tick %u", PUMP_CAP_TIMES, m->tick);
    } else {
        putk(K("state_note"), 9, col + 12, A_DIM, "tick %u", m->tick);
    }
#undef K
}

/*
 * One plain line for what went wrong, from what this screen already shows: the client's own counts, and
 * for the single service whether it was restarted and how it was last seen. At most 48 columns.
 */
static void what_went_wrong(int idx, char *text, size_t size)
{
    const pdash_msg_t *m = &pump[idx].m;
    unsigned long wrong = m->wrong;

    if (idx == 1) {
        if (wrong > 0) {
            snprintf(text, size, "%lu wrong answer%s delivered", wrong, plural(wrong));
        } else if (m->alarm_tick != 0) {
            snprintf(text, size, "0 wrong answers; refused rather than guess");
        } else if (grp.faults_masked > 0) {
            snprintf(text, size, "0 wrong answers; %lu fault%s masked", grp.faults_masked, plural(grp.faults_masked));
        } else {
            snprintf(text, size, "nothing went wrong");
        }
        return;
    }
    if (m->alarm_tick == 0) {
        if (wrong == 0) {
            snprintf(text, size, "nothing went wrong");
        } else {
            snprintf(text, size, "%lu wrong answer%s, service looked healthy", wrong, plural(wrong));
        }
    } else if (strcmp(bare_state, "NOT ANSWERING") == 0) {
        if (wrong == 0) {
            snprintf(text, size, "a hang, not a death; the pump stopped");
        } else {
            snprintf(text, size, "%lu wrong answer%s, then a hang", wrong, plural(wrong));
        }
    } else if (svc_starts > 1) {
        snprintf(text, size, "crashed; restarted with a count of 0");
    } else if (strcmp(bare_state, "CRASHED") == 0) {
        snprintf(text, size, "the service crashed; the pump stopped");
    } else {
        snprintf(text, size, "no answer from the service; the pump stopped");
    }
}

static void draw_outcome(int idx, int col)
{
    const pdash_msg_t *m = &pump[idx].m;
    char why[49]; /* a panel is 48 columns wide */
    char v[16], rx[16];
    long times10 = (long)m->max_rate_ul * 10 / PUMP_RX_RATE_UL;

    if (!pump[idx].seen || m->outcome == PUMP_RUNNING) {
        return;
    }
    ml(v, sizeof v, m->delivered_ul);
    ml(rx, sizeof rx, PUMP_RX_VOLUME_UL);
    /* The word, by the limits of pump.h; under it the numbers; under them what went wrong. */
    char K1[24], K2[24], K3[24];

    snprintf(K1, sizeof K1, "%soutcome", idx == 0 ? "l." : "r.");
    snprintf(K2, sizeof K2, "%snumbers", idx == 0 ? "l." : "r.");
    snprintf(K3, sizeof K3, "%swhy", idx == 0 ? "l." : "r.");
    /* For the viewer: the outcome's numbers, to stand after the word on the same row. */
    char K4[24], num[64];

    snprintf(K4, sizeof K4, "%soutnum", idx == 0 ? "l." : "r.");
    if (m->outcome == PUMP_AS_PRESCRIBED) {
        char pk[16];

        mlh(pk, sizeof pk, m->max_rate_ul);
        snprintf(num, sizeof num, "%s mL at %s mL/h", v, pk);
    } else if (m->outcome == PUMP_ALARM || m->outcome == PUMP_UNDER_INFUSION ||
               m->delivered_ul > pump_over_infusion_volume_ul()) {
        snprintf(num, sizeof num, "%s mL of %s mL", v, rx);
    } else {
        snprintf(num, sizeof num, "%ld.%ld times too fast", times10 / 10, times10 % 10);
    }
    vf_text(K4, num, A_BOLD);
    switch (m->outcome) {
    case PUMP_AS_PRESCRIBED:
        putk(K1, OUTCOME_ROW, col, A_GREEN, "DELIVERED AS PRESCRIBED");
        putk(K2, OUTCOME_ROW + 1, col, A_BOLD, "gave %s mL of %s mL prescribed", v, rx);
        break;
    case PUMP_ALARM:
        putk(K1, OUTCOME_ROW, col, A_YELLOW, "STOPPED WITH ALARM");
        putk(K2, OUTCOME_ROW + 1, col, A_BOLD, "stopped at tick %u, %s mL of %s mL given", m->alarm_tick, v, rx);
        break;
    case PUMP_UNDER_INFUSION:
        putk(K1, OUTCOME_ROW, col, A_RED, "UNDER-INFUSION");
        putk(K2, OUTCOME_ROW + 1, col, A_BOLD, "gave %s mL of %s mL prescribed", v, rx);
        break;
    default:
        putk(K1, OUTCOME_ROW, col, A_ALARM, " OVER-INFUSION ");
        if (m->delivered_ul > pump_over_infusion_volume_ul()) {
            putk(K2, OUTCOME_ROW + 1, col, A_BOLD, "gave %s mL of %s mL prescribed", v, rx);
        } else {
            putk(K2, OUTCOME_ROW + 1, col, A_BOLD, "ran at %ld.%ld times the prescribed rate", times10 / 10, times10 % 10);
        }
        break;
    }
    what_went_wrong(idx, why, sizeof why);
    putk(K3, OUTCOME_ROW + 2, col, A_DIM, "%s", why);
}

static int state_attr(const char *s)
{
    if (strcmp(s, "HEALTHY") == 0) {
        return A_GREEN;
    }
    if (strcmp(s, "RESTARTING") == 0 || strcmp(s, "RESYNCING") == 0 || strcmp(s, "SUSPECT") == 0) {
        return A_YELLOW;
    }
    return A_RED;
}

/* Builds the picture in the grid; every text is also put into the viewer's frame when there is one. */
static void build(const char *caption)
{
    static const char *const names[] = { "faults injected", "faults masked", "restarts completed", "resyncs completed",
                                         "requests refused", "wrong answers delivered" };
    char k[24];

    clear_grid();
    fill(0, 0, COLS, A_CAPTION, ' ');
    putk("caption", 0, 1, A_CAPTION, "%s", caption);
    putk("l.title", 2, 2, A_BOLD, "RESTART ONLY  one service, restarted if it dies");
    if (grp.ok && grp.scrub_every > 0) {
        putk("r.title", 2, 52, A_BOLD, "PROTECTED  tmr_proxy -s %lu + 3 replicas", grp.scrub_every);
    } else {
        putk("r.title", 2, 52, A_BOLD, "PROTECTED  tmr_proxy + 3 replicas");
    }
    draw_pump(0, 2);
    draw_pump(1, 52);

    put(11, 2, A_DIM, "SERVICE");
    putk("svc.state", 11, 12, strcmp(bare_state, "RUNNING") == 0 ? A_GREEN : strcmp(bare_state, "RESTARTED") == 0 ? A_YELLOW : A_RED,
        "%s", bare_state);
    if (svc_starts > 1) {
        char c[16], g[16];

        ml(c, sizeof c, svc_count_ul);
        ml(g, sizeof g, pump[0].m.delivered_ul);
        putk("svc.note1", 12, 2, A_DIM, "restarted after it died: %lu", svc_starts - 1);
        putk("svc.note2", 13, 2, A_YELLOW, "its count: %s mL delivered", c);
        putk("svc.note3", 14, 2, A_YELLOW, "the pump had given %s mL", g);
        /* for the viewer: the restarted service's own count, beside what the pump has really given */
        char t[64];

        snprintf(t, sizeof t, "restarted, count %s mL", c);
        vf_text("svc.count", t, A_RED);
    }
    put(10, 52, A_DIM, "PROXY");
    putk("proxy.state", 10, 62, grp.ok ? A_GREEN : A_RED, "%s", grp.ok ? "RUNNING" : "NOT RUNNING");
    put(11, 52, A_DIM, "GROUP");
    if (grp.ok) {
        putk("grp.mode", 11, 62, strcmp(grp.mode, "TRIPLEX") == 0 ? A_GREEN : strcmp(grp.mode, "SAFE_STOP") == 0 ? A_ALARM : A_YELLOW,
            " %s ", grp.mode);
        for (int i = 0; i < 3; i++) {
            put(12 + i, 52, A_DIM, "r%d", i);
            snprintf(k, sizeof k, "grp.r%d.state", i);
            putk(k, 12 + i, 56, state_attr(grp.state[i]), "%-10s", grp.state[i]);
            snprintf(k, sizeof k, "grp.r%d.gen", i);
            putk(k, 12 + i, 68, A_DIM, "gen %u", grp.gen[i]);
        }
        if (grp.scrub_every > 0) {
            putk("grp.scrub", 15, 52, A_CYAN, "SCRUB every %lu requests: %lu done", grp.scrub_every, grp.scrubs_completed);
        }
    } else {
        putk("grp.mode", 11, 62, A_DIM, "not running");
    }
    draw_outcome(0, 2);
    draw_outcome(1, 52);

    put(21, 2, A_DIM, "WHAT THE PROXY DID");
    for (int i = 0; i < EVENTS; i++) {
        put(22 + i, 4, event_attr[i], "%s", events[i]);
    }

    put(27, 42, A_DIM, "RESTART ONLY");
    put(27, 62, A_DIM, "PROTECTED");
    for (int i = 0; i < 6; i++) {
        unsigned long v[2];

        v[0] = i == 0   ? injected[0]
               : i == 2 ? (svc_starts > 1 ? svc_starts - 1 : 0)
               : i == 4 ? pump[0].m.refused
               : i == 5 ? pump[0].m.wrong
                        : 0;
        v[1] = i == 0   ? injected[1]
               : i == 1 ? grp.faults_masked
               : i == 2 ? grp.restarts
               : i == 3 ? grp.resyncs_completed
               : i == 4 ? pump[1].m.refused
                        : pump[1].m.wrong;
        snprintf(k, sizeof k, "cnt.name.%d", i);
        putk(k, 28 + i, 14, A_BOLD, "%s", names[i]);
        for (int j = 0; j < 2; j++) {
            int a = A_BOLD;

            if (i == 5 && v[j] > 0) {
                a = A_RED;
            } else if (i == 4 && v[j] > 0) {
                a = A_YELLOW;
            }
            snprintf(k, sizeof k, "cnt.%s.%d", j == 0 ? "l" : "r", i);
            putk(k, 28 + i, j == 0 ? 44 : 62, a, "%7lu", v[j]);
        }
    }
    putk("simulation", 33, 72, A_DIM, "a simulation");
}

static void draw(const char *caption)
{
    build(caption);
    show();
}

static const char *the_caption = "";
static uint64_t t0_ms;

/* One frame of the viewer's stream: the same picture, as texts and the numbers it is drawn from. */
static void emit(const char *why, int side, uint32_t tick)
{
    struct timespec ts;
    uint64_t ms;

    if (!vf_on()) {
        return;
    }
    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    ms = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
    vf_frame_begin(why, side, tick, ms - t0_ms);
    build(the_caption);
    vf_num("rx_ul", PUMP_RX_VOLUME_UL);
    vf_num("over_ul", pump_over_infusion_volume_ul());
    vf_num("cap_ul", (long long)PUMP_RX_VOLUME_UL * PUMP_CAP_TIMES);
    vf_num("rx_rate_ul", PUMP_RX_RATE_UL);
    vf_num("rate_tol_permille", PUMP_RATE_TOL_PERMILLE);
    vf_num("meter_ul", 150000L * PUMP_TICK_S / 3600); /* the rate meter's full scale: 150 mL/h */
    vf_text("meter_max", "150 mL/h", A_DIM);
    for (int i = 0; i < 2; i++) {
        const pdash_msg_t *m = &pump[i].m;
        char k[24];
        const char *p = i == 0 ? "l." : "r.";

#define N(name, v) (snprintf(k, sizeof k, "%s%s", p, name), vf_num(k, (long long)(v)))
        N("seen", pump[i].seen);
        N("tick", pump[i].seen ? m->tick : 0);
        N("delivered_ul", pump[i].seen ? m->delivered_ul : 0);
        N("rate_ul", pump[i].seen ? m->rate_ul : 0);
        N("running", !pump[i].seen || m->outcome == PUMP_RUNNING);
        N("alarm", pump[i].seen && m->alarm_tick != 0);
        N("max_rate_ul", pump[i].seen ? m->max_rate_ul : 0);
#undef N
        if (pump[i].seen) {
            /* the pump's display: the rate now; and the highest rate it ran */
            char r[16], t[40];

            mlh(r, sizeof r, m->rate_ul);
            snprintf(k, sizeof k, "%sdisp", p);
            vf_text(k, r, too_fast(m->rate_ul) ? A_RED : A_BOLD);
            mlh(r, sizeof r, m->max_rate_ul);
            snprintf(t, sizeof t, "peak %s mL/h", r);
            snprintf(k, sizeof k, "%speak", p);
            vf_text(k, t, too_fast(m->max_rate_ul) ? A_RED : A_BOLD);
        }
    }
    vf_num("svc.restarts", svc_starts > 1 ? (long long)(svc_starts - 1) : 0);
    vf_frame_end(events, event_attr, EVENTS);
}

/* The text of an answer of the dose service, for the viewer: the rate it orders, as the dash shows a rate. */
static uint64_t now_ms(void)
{
    struct timespec ts;

    (void)clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

int main(int argc, char **argv)
{
    const char *caption = "";
    const char *title = "";
    const char *status = "/dev/tmr/dose.tmr/status";
    const char *plog = NULL;
    const char *blog = NULL;
    unsigned long hold_ms = 3000;
    uint64_t last_draw = 0;
    uint64_t down_since = 0;
    name_attach_t *att;
    int opt;
    const char *stream = NULL;
    int scene = 0, of = 0;
    unsigned long seed = 0;
    int picture = 1;            /* draw on the terminal; not when the stream goes to standard output */
    uint32_t refused_seen = 0;  /* the protected pump's requests without an answer, at its last message */

    while ((opt = getopt(argc, argv, "c:s:P:B:H:j:k:T:")) != -1) {
        switch (opt) {
        case 'c':
            caption = optarg;
            break;
        case 's':
            status = optarg;
            break;
        case 'P':
            plog = optarg;
            break;
        case 'B':
            blog = optarg;
            break;
        case 'j':
            stream = optarg;
            break;
        case 'T':
            title = optarg;
            break;
        case 'k':
            (void)sscanf(optarg, "%d:%d:%lu", &scene, &of, &seed);
            break;
        case 'H':
            hold_ms = strtoul(optarg, NULL, 10);
            break;
        default:
            fprintf(stderr, "usage: pump_dash [-c <caption>] [-s <status file>] [-P <proxy log>] [-B <service log>] "
                            "[-H <ms>] [-j <stream file>|-] [-k <scene>:<of>:<seed>] [-T <title>]\n");
            return 2;
        }
    }
    vf_setup("pump");
    if (stream != NULL) {
        if (vf_open(stream) != 0) {
            fprintf(stderr, "pump_dash: %s: %s\n", stream, strerror(errno));
            return 1;
        }
        picture = strcmp(stream, "-") != 0;
        the_caption = caption;
        t0_ms = now_ms();
        vf_scene(scene, of, seed, caption, title);
    }
    att = name_attach(NULL, "pump_dash", 0);
    if (att == NULL) {
        fprintf(stderr, "pump_dash: name_attach(pump_dash): %s\n", strerror(errno));
        return 1;
    }
    {
        int r = 0, c = 0;

        if (tcgetsize(STDOUT_FILENO, &r, &c) == 0 && r > 0) {
            term_rows = r;
        }
    }
    /* The whole terminal is cleared at the start of every scene, as the command "clear" does it: the
     * cursor is taken home first, then the display is erased. */
    if (picture) {
        (void)write(STDOUT_FILENO, "\033[?25l\033[0m\033[H\033[2J", 17);
    }
    for (;;) {
        union {
            struct _pulse pulse;
            pdash_msg_t   m;
        } rx;
        struct _msg_info info;
        uint64_t timeout = 50000000u; /* look at the group and the logs at least this often */
        uint64_t t;
        rcvid_t rcvid;

        (void)TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, NULL, &timeout, NULL);
        rcvid = MsgReceive(att->chid, &rx, sizeof rx, &info);
        if (rcvid > 0) {
            if (info.msglen >= (int64_t)sizeof rx.m && rx.m.type == PDASH_MSG_TYPE && rx.m.index < 2) {
                pump[rx.m.index].seen = 1;
                pump[rx.m.index].m = rx.m;
                (void)MsgReply(rcvid, EOK, NULL, 0);
                if (vf_on()) {
                    if (rx.m.index == 1) {
                        /* The protected pump had an answer for this tick unless its count of requests without
                         * one went up. */
                        vf_client_tick(rx.m.tick, rx.m.refused == refused_seen);
                        refused_seen = rx.m.refused;
                    }
                    read_status(status);
                    tail(0, blog);
                    tail(1, plog);
                    emit("tick", rx.m.index, rx.m.tick);
                }
            } else {
                (void)MsgError(rcvid, EINVAL);
            }
        } else if (rcvid == 0 && rx.pulse.code == _PULSE_CODE_DISCONNECT) {
            (void)ConnectDetach(rx.pulse.scoid);
        }
        t = now_ms();
        if (t - last_draw >= 60u) {
            read_status(status);
            tail(0, blog);
            tail(1, plog);
            if (picture) {
                draw(caption);
            }
            last_draw = t;
        }
        if (pump[0].seen && pump[1].seen && pump[0].m.outcome != PUMP_RUNNING && pump[1].m.outcome != PUMP_RUNNING) {
            if (down_since == 0) {
                down_since = t;
            } else if (t - down_since >= hold_ms) {
                break;
            }
        }
    }
    read_status(status);
    tail(0, blog);
    tail(1, plog);
    emit("end", -1, 0);
    if (!picture) {
        return 0;
    }
    draw(caption);
    /* No line feed here. At exactly 34 rows a line feed on the bottom row moved the whole picture up by one
     * line at the end of every scene; the demo's script writes one line feed after its last scene instead. */
    (void)write(STDOUT_FILENO, "\033[0m\033[?25h", 10);
    return 0;
}
