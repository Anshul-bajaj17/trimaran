/*
 * dash [-c <caption>] [-s <status file>] [-P <proxy log>] [-B <service log>] [-H <ms>]
 *      [-j <stream file>|-] [-k <scene>:<of>:<seed>] [-T <title>] [-K]
 *
 * The demo's screen, on the QNX target: two landers side by side, the
 * protected group, what happened to it, and the counters. PLAN.md 2.10.
 * On the left the comparison lander: one guidance_svc, restarted if it
 * dies (demo/restarter.c). On the right the
 * protected lander: tmr_proxy in front of three replicas.
 * ANSI escape sequences only. The picture is 100 columns by 34 rows; the
 * terminal is cleared when the program starts, which is at the start of each
 * scene, and in a taller window the rows below the picture are kept empty.
 *
 * Where each thing on the screen comes from:
 *   the landers    telemetry, one message per tick from each lander_sim,
 *                  sent to the name "dash" and answered at once
 *   the group      the proxy's status device (-s): mode, each replica's
 *                  state and generation, faults_masked, restarts,
 *                  resyncs_completed
 *   the events     the proxy's log (-P), read as it grows: a replica that
 *                  leaves the group and why, its restart, the check of the
 *                  new replica's state against the two healthy ones (size
 *                  and digest of each), its return. The replicas' own lines
 *                  are in the same log, since they write to the proxy's
 *                  output; each fault a service takes is one of them
 *   faults injected  the lines in which a service says it has taken a fault:
 *                  the replicas' in the proxy's log, the single service's
 *                  in its own log (-B)
 *   the service    on the left, from the same log (-B): the line the service
 *                  prints each time it has registered its name (every one
 *                  after the first is a restart), and the fault lines
 *   the outcome    under each lander when it is down: SOFT LANDING in green,
 *                  HARD LANDING in yellow or CRASHED in red, with the speed,
 *                  by the limits of lander.h (landing_class()); and under
 *                  it one line that says what went wrong
 * Nothing on the screen is a time or a rate: counts and simulation values.
 *
 * -j  also write the stream of the graphical viewer (viewer/, PLAN.md 6.11)
 *     to this file, appended to: every text this screen draws, with its
 *     colour, once a tick of either lander and once for each event
 *     (demo/viewer_feed.h). With "-" the stream goes to standard output and
 *     no picture is drawn. -k names the scene for the stream.
 *
 * The PROXY is drawn in every scene (decision 52, item b; PLAN.md 6.17.8),
 * above the group, with one word. Without -K it is RUNNING while the
 * status device can be read and NOT RUNNING while it cannot: that proxy is
 * not started again, and nothing in its scene kills it.
 *
 * -K  the proxy is itself supervised: it runs with -k <record> under the
 *     demo's own slm, and the scene kills it (the fifth scene; PLAN.md
 *     13.13). The PROXY's word is then RUNNING, KILLED, TAKING BACK (it has
 *     been started again and asks the old replicas for the state),
 *     RESTARTED (three new replicas hold the state and the group serves
 *     again) or SAFE STOP. KILLED is known when the
 *     proxy's status device can no longer be read; the rest from the proxy's
 *     log, which our slm configuration opens for appending at every start. With -K "faults injected"
 *     counts the kills: there is no other fault in that scene. After a
 *     restart the new proxy numbers its requests from 1 again, so its
 *     numbers are no longer the client's ticks; nothing in that scene uses
 *     them.
 *
 * It ends when both landers are down and -H milliseconds (default 3000)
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

#include "lander.h"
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
    int        seen;
    dash_msg_t m;
} lander[2];

static struct {
    char     mode[24];
    char     state[3][24];
    unsigned gen[3];
    unsigned long faults_masked, restarts, resyncs_completed;
    int      ok;
} grp;

#define EVENTS 4
static char events[EVENTS][COLS];
static int  event_attr[EVENTS];
static unsigned long injected[2];
static unsigned long svc_starts;       /* times the single service registered its name: the first start, and its restarts */
static char bare_state[24] = "STARTING";
static int kept;                       /* -K: the proxy is supervised, and the scene kills it */
static char proxy_state[24] = "RUNNING";
static int proxy_was_up;               /* the status device has been read once */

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
               || sscanf(line, "resyncs_completed=%lu", &grp.resyncs_completed) == 1);
    }
    grp.ok = 1;
    proxy_was_up = 1;
    vf_status_done();
}

static void proxy_killed(void);

/* After each look at the status device: with -K, a device that was there and is gone is a proxy that is gone.
 * Without -K the proxy's word is only whether the device can be read. */
static void look(const char *status)
{
    read_status(status);
    if (!kept) {
        snprintf(proxy_state, sizeof proxy_state, "%s", grp.ok ? "RUNNING" : "NOT RUNNING");
    } else if (!grp.ok && proxy_was_up) {
        proxy_killed();
    }
}

static const char *why_text(const char *kind)
{
    if (strncmp(kind, "mismatch", 8) == 0) {
        return "its answer was outvoted";
    }
    if (strncmp(kind, "timeout", 7) == 0) {
        return "it did not answer in time";
    }
    if (strncmp(kind, "get_state_timeout", 17) == 0) {
        return "it did not give its state in time";
    }
    return "it crashed";
}

static void emit(const char *why, int side, uint32_t tick);

/* -K: the proxy is gone. Said once for each time it goes. */
static void proxy_killed(void)
{
    uint32_t tick = lander[1].seen ? lander[1].m.tick : 0;

    if (strcmp(proxy_state, "KILLED") == 0 || strcmp(proxy_state, "TAKING BACK") == 0) {
        return;
    }
    snprintf(proxy_state, sizeof proxy_state, "KILLED");
    injected[1]++;
    vf_event_type("fault.kill", -1, (long)tick);
    event(A_RED, "proxy killed at tick %u", (unsigned)tick);
    emit("event", -1, 0); /* a frame of its own: the proxy may be serving again before the next tick */
}

/* -K: a line of the proxy's log about its own restart. Returns 1 if it was one. */
static int on_proxy_line(const char *line)
{
    char d[24], agree[16], reason[40];
    int n;

    if (strcmp(line, "tmr_proxy: keep: start=read") == 0) {
        proxy_killed(); /* if the status device was never seen to go */
        snprintf(proxy_state, sizeof proxy_state, "TAKING BACK");
        vf_event_type("proxy.restarted", -1, -1);
        event(A_YELLOW, "proxy started again by slm; it asks the old replicas for the state");
        return 1;
    }
    if (sscanf(line, "tmr_proxy: takeover: verdict=take_over digest=%23s agree=%15s of survivors=%d", d, agree, &n) == 3) {
        vf_event_type("proxy.state_taken", -1, -1);
        event(A_CYAN, "state taken back: r%s agree, digest %.8s", agree, d);
        return 1;
    }
    if (strncmp(line, "tmr_proxy: takeover completed:", 30) == 0) {
        snprintf(proxy_state, sizeof proxy_state, "RESTARTED");
        vf_event_type("proxy.serving", -1, -1);
        event(A_GREEN, "3 new replicas hold the state; old ones stopped; serving again");
        return 1;
    }
    if (sscanf(line, "tmr_proxy: takeover: verdict=safe_stop reason=%39s", reason) == 1) {
        snprintf(proxy_state, sizeof proxy_state, "SAFE STOP");
        vf_event_type("proxy.safe_stop", -1, -1);
        event(A_RED, "fewer than two old replicas agree: SAFE_STOP");
        return 1;
    }
    /* The three new replicas of a take-over are not restarts of a replica: no line for each. */
    return strcmp(proxy_state, "TAKING BACK") == 0 && strncmp(line, "tmr_proxy: starting: slot=", 26) == 0;
}

/* One line of the proxy's log (which carries the replicas' lines too), or of the unprotected service's. */
static void on_line(int which, const char *line)
{
    int slot, a, b;
    unsigned gen;
    long abytes, bbytes, bytes;
    char kind[48], ad[24], bd[24], d[24];
    unsigned long tick;

    if (which == 0 && strncmp(line, "guidance_svc: ", 14) == 0 && strstr(line, " started pid=") != NULL) {
        svc_starts++;
        snprintf(bare_state, sizeof bare_state, svc_starts > 1 ? "RESTARTED" : "RUNNING");
        if (kept && svc_starts > 1) {
            injected[0]++; /* -K: the scene killed it; a service that is killed says nothing of it itself */
        }
        return;
    }
    if (which == 1 && kept && on_proxy_line(line)) {
        return;
    }
    if (strncmp(line, "guidance_svc: ", 14) == 0 && strstr(line, " fault seed=") != NULL) {
        injected[which]++;
        if (which == 0) {
            if (strstr(line, "kind=crash") != NULL) {
                snprintf(bare_state, sizeof bare_state, "CRASHED");
            } else if (strstr(line, "kind=hang") != NULL) {
                snprintf(bare_state, sizeof bare_state, "NOT ANSWERING");
            }
        } else if (sscanf(line, "guidance_svc: guidance.tmr.r%d.g%u fault seed=%*s tick=%lu kind=%47s", &slot, &gen,
                          &tick, kind) == 4) {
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
        event(strstr(line, "masked=yes") != NULL ? A_YELLOW : A_RED, "r%d out of the vote: %s%s", slot, why_text(kind),
              strstr(line, "masked=yes") != NULL ? "; the other two agree, the answer stands" : "");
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
        event(A_GREEN, "r%d read back %ld B %.8s, the same: rejoined", slot, bytes, d);
    } else if (sscanf(line, "tmr_proxy: no majority: seq=%lu", &tick) == 1) {
        vf_event_type("no_majority", -1, (long)tick);
        event(A_RED, "tick %lu: no two replicas gave the same answer; the proxy refuses to answer", tick);
    } else if (sscanf(line, "tmr_proxy: resync aborted: slot=%d", &slot) == 1) {
        vf_event_type("resync_aborted", slot, -1);
        event(A_RED, "r%d: copying the state was given up", slot);
    } else if (sscanf(line, "tmr_proxy: start failed: slot=%d gen=%u pid=%*d kind=%47s", &slot, &gen, kind) == 3) {
        /* A restart that was begun and not completed: the counter "restarts completed" does not count it. */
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

/* ---- Drawing ------------------------------------------------------------- */

#define TRACK_TOP    4
#define TRACK_GROUND 16 /* the ground line */
#define OUTCOME_ROW  18 /* how the lander came down; the line under it says what went wrong */

static void draw_lander(int idx, int col)
{
    const dash_msg_t *m = &lander[idx].m;
    int64_t alt = lander[idx].seen ? m->alt_mm : LANDER_ALT0_MM;
    int span = TRACK_GROUND - 3 - TRACK_TOP;
    int top = TRACK_TOP + span - (int)(alt * span / LANDER_ALT0_MM);

    if (top < TRACK_TOP) {
        top = TRACK_TOP;
    }
    if (top > TRACK_GROUND - 3) {
        top = TRACK_GROUND - 3;
    }
    fill(TRACK_GROUND, col - 4, 15, A_DIM, '=');
    if (m->outcome == OUTCOME_CRASHED) {
        put(TRACK_GROUND - 2, col, A_RED, " \\*/ ");
        put(TRACK_GROUND - 1, col, A_RED, "*_*_*");
        return;
    }
    put(top, col, A_BOLD, "  A  ");
    put(top + 1, col, A_BOLD, " /o\\ ");
    put(top + 2, col, A_BOLD, "/___\\");
    if (m->outcome == OUTCOME_FLYING && lander[idx].seen) {
        if (m->throttle > 30 && top + 3 < TRACK_GROUND) {
            put(top + 3, col, A_YELLOW, m->throttle > 500 ? " \\|/ " : "  |  ");
        }
        if (m->throttle > 700 && top + 4 < TRACK_GROUND) {
            put(top + 4, col, A_YELLOW, "  '  ");
        }
    }
}

/* A speed in mm/s as tenths of a metre per second, rounded to the nearest: 766 is 8, shown as 0.8 m/s. */
static int tenths(int mmps)
{
    return (abs(mmps) + 50) / 100;
}

static void draw_stats(int idx, int col)
{
    const dash_msg_t *m = &lander[idx].m;
    const char *p = idx == 0 ? "l." : "r.";
    char k[24];

#define K(name) (snprintf(k, sizeof k, "%s%s", p, name), k)
    if (!lander[idx].seen) {
        putk(K("waiting"), 5, col, A_DIM, "waiting for the lander");
        return;
    }
    put(4, col, A_DIM, "ALTITUDE");
    putk(K("alt"), 4, col + 10, A_BOLD, "%5d m", m->alt_mm / 1000);
    put(5, col, A_DIM, "SPEED");
    putk(K("speed"), 5, col + 10, A_BOLD, "%3d.%d m/s %s", tenths(m->vel_mmps) / 10, tenths(m->vel_mmps) % 10,
         m->vel_mmps <= 0 ? "down" : "up");
    put(6, col, A_DIM, "THROTTLE");
    putk(K("throttle"), 6, col + 10, A_BOLD, "%5d %%", m->throttle / 10);
    put(7, col, A_DIM, "FUEL");
    putk(K("fuel"), 7, col + 10, A_BOLD, "%5d %%", m->fuel_permille / 10);
    put(9, col, A_DIM, "FLYING BY");
    if (m->backup_since != 0) {
        putk(K("law"), 9, col + 10, A_YELLOW, "BACKUP LAW");
        putk(K("law_note"), 10, col + 10, A_YELLOW, "since tick %u", m->backup_since);
    } else {
        putk(K("law"), 9, col + 10, A_GREEN, "GUIDANCE");
        if (m->backup_from != 0) {
            /* On the right there are 20 columns for it; it is drawn there only when the proxy came back (-K). */
            putk(K("law_note"), 10, col + 10, A_DIM, idx == 1 ? "again, %u on backup" : "again, after %u on backup", m->refused);
        }
    }
#undef K
}

static const char *plural(unsigned long n)
{
    return n == 1 ? "" : "s";
}

/*
 * One plain line for what went wrong with a lander's guidance, from what
 * this screen already shows: the client's own counts, and for the single
 * service whether it was ever restarted and how it was last seen.
 */
static void what_went_wrong(int idx, char *text, size_t size)
{
    const dash_msg_t *m = &lander[idx].m;
    unsigned long wrong = m->wrong;
    unsigned long unanswered = m->refused;

    if (idx == 1) {
        if (wrong > 0) {
            snprintf(text, size, "%lu wrong answer%s delivered", wrong, plural(wrong));
        } else if (unanswered > 0 && kept && strcmp(grp.mode, "SAFE_STOP") != 0) {
            /* -K: nothing was refused. There was no proxy to ask while it was started again. */
            snprintf(text, size, "0 wrong answers; %lu tick%s without the proxy", unanswered, plural(unanswered));
        } else if (unanswered > 0) {
            snprintf(text, size, "0 wrong answers; refused %lu rather than guess", unanswered);
        } else if (grp.faults_masked > 0) {
            snprintf(text, size, "0 wrong answers; %lu fault%s masked", grp.faults_masked, plural(grp.faults_masked));
        } else {
            snprintf(text, size, "nothing went wrong");
        }
        return;
    }
    if (wrong == 0 && unanswered == 0) {
        snprintf(text, size, "nothing went wrong");
    } else if (unanswered == 0) {
        /* Every tick was answered and nothing died, so nothing was restarted. */
        snprintf(text, size, "%lu wrong answer%s, service looked healthy", wrong, plural(wrong));
    } else if (strcmp(bare_state, "NOT ANSWERING") == 0) {
        if (wrong == 0) {
            snprintf(text, size, "a hang, not a death: %lu ticks unanswered", unanswered);
        } else if (svc_starts > 1) {
            snprintf(text, size, "%lu wrong answer%s after restart, then a hang", wrong, plural(wrong));
        } else {
            snprintf(text, size, "%lu wrong answer%s, then a hang, not a death", wrong, plural(wrong));
        }
    } else if (wrong == 0) {
        snprintf(text, size, "no answer from guidance for %lu tick%s", unanswered, plural(unanswered));
    } else if (svc_starts > 1) {
        snprintf(text, size, "%lu wrong answer%s after restart, %lu unanswered", wrong, plural(wrong), unanswered);
    } else {
        snprintf(text, size, "%lu wrong answer%s, %lu ticks unanswered", wrong, plural(wrong), unanswered);
    }
}

/* How the lander came down, in the words and by the limits of lander.h, and under it what went wrong. */
static void draw_outcome(int idx, int col)
{
    const dash_msg_t *m = &lander[idx].m;
    char why[48]; /* a panel is 48 columns wide */
    int speed = m->touchdown_mmps;

    if (!lander[idx].seen || m->outcome == OUTCOME_FLYING) {
        return;
    }
    {
        const char *p = idx == 0 ? "l." : "r.";
        char k1[24], k2[24], k3[24];

        snprintf(k1, sizeof k1, "%soutcome", p);
        snprintf(k2, sizeof k2, "%swhy", p);
        snprintf(k3, sizeof k3, "%slanding", p);
        switch (landing_class(speed)) {
        case LANDING_SOFT:
            putk(k1, OUTCOME_ROW, col, A_GREEN, "SOFT LANDING at %d.%d m/s", tenths(speed) / 10, tenths(speed) % 10);
            vf_text(k3, "soft", A_GREEN);
            break;
        case LANDING_HARD:
            putk(k1, OUTCOME_ROW, col, A_YELLOW, "HARD LANDING at %d.%d m/s", tenths(speed) / 10, tenths(speed) % 10);
            vf_text(k3, "hard", A_YELLOW);
            break;
        default:
            putk(k1, OUTCOME_ROW, col, A_ALARM, " CRASHED at %d.%d m/s ", tenths(speed) / 10, tenths(speed) % 10);
            vf_text(k3, "crash", A_ALARM);
            break;
        }
        what_went_wrong(idx, why, sizeof why);
        putk(k2, OUTCOME_ROW + 1, col, A_BOLD, "%s", why);
    }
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
    /* "restarts completed": a replica that is back in the vote, or a start of the single service
     * after the first. A restart that was begun and given up is in the events above, not in this count. */
    static const char *const names[] = { "faults injected", "faults masked", "restarts completed", "resyncs completed",
                                         "requests refused", "wrong answers delivered" };
    char k[24];

    clear_grid();
    fill(0, 0, COLS, A_CAPTION, ' ');
    putk("caption", 0, 1, A_CAPTION, "%s", caption);
    putk("l.title", 2, 2, A_BOLD, "RESTART ONLY  one service, restarted if it dies");
    putk("r.title", 2, 52, A_BOLD, "PROTECTED  tmr_proxy + 3 replicas");
    draw_lander(0, 6);
    draw_lander(1, 56);
    draw_stats(0, 20);
    draw_stats(1, 70);
    draw_outcome(0, 2);
    draw_outcome(1, 52);

    put(12, 20, A_DIM, "SERVICE");
    putk("svc.state", 12, 30,
         strcmp(bare_state, "RUNNING") == 0 ? A_GREEN : strcmp(bare_state, "RESTARTED") == 0 ? A_YELLOW : A_RED, "%s",
         bare_state);
    if (svc_starts > 1) {
        putk("svc.note1", 13, 20, A_DIM, "restarted after it died: %lu", svc_starts - 1);
        putk("svc.note2", 14, 20, A_DIM, "restarted without its state");
    }
    /* In every scene (decision 52, item b). */
    put(11, 70, A_DIM, "PROXY");
    putk("proxy.state", 11, 80,
         strcmp(proxy_state, "RUNNING") == 0 ? A_GREEN
         : strcmp(proxy_state, "KILLED") == 0 || strcmp(proxy_state, "NOT RUNNING") == 0 ? A_RED
         : strcmp(proxy_state, "SAFE STOP") == 0 ? A_ALARM : A_YELLOW, "%s", proxy_state);
    put(12, 70, A_DIM, "GROUP");
    if (grp.ok) {
        putk("grp.mode", 12, 80,
             strcmp(grp.mode, "TRIPLEX") == 0 ? A_GREEN : strcmp(grp.mode, "SAFE_STOP") == 0 ? A_ALARM : A_YELLOW, " %s ",
             grp.mode);
        for (int i = 0; i < 3; i++) {
            put(13 + i, 70, A_DIM, "r%d", i);
            snprintf(k, sizeof k, "grp.r%d.state", i);
            putk(k, 13 + i, 74, state_attr(grp.state[i]), "%-10s", grp.state[i]);
            snprintf(k, sizeof k, "grp.r%d.gen", i);
            putk(k, 13 + i, 86, A_DIM, "gen %u", grp.gen[i]);
        }
    } else {
        putk("grp.mode", 12, 80, A_DIM, "not running");
    }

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
               : i == 4 ? lander[0].m.refused
               : i == 5 ? lander[0].m.wrong
                        : 0;
        v[1] = i == 0   ? injected[1]
               : i == 1 ? grp.faults_masked
               : i == 2 ? grp.restarts
               : i == 3 ? grp.resyncs_completed
               : i == 4 ? lander[1].m.refused
                        : lander[1].m.wrong;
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
    vf_num("alt0_mm", LANDER_ALT0_MM);
    for (int i = 0; i < 2; i++) {
        const dash_msg_t *m = &lander[i].m;
        char k[24];
        const char *p = i == 0 ? "l." : "r.";

#define N(name, v) (snprintf(k, sizeof k, "%s%s", p, name), vf_num(k, (long long)(v)))
        N("seen", lander[i].seen);
        N("tick", lander[i].seen ? m->tick : 0);
        N("alt_mm", lander[i].seen ? m->alt_mm : LANDER_ALT0_MM);
        N("throttle", lander[i].seen ? m->throttle : 0); /* 0 to 1000 */
        N("outcome", lander[i].seen ? m->outcome : OUTCOME_FLYING); /* 0 flying, 1 landed, 2 crashed */
#undef N
    }
    vf_num("svc.restarts", svc_starts > 1 ? (long long)(svc_starts - 1) : 0);
    vf_frame_end(events, event_attr, EVENTS);
}

/* The text of an answer of guidance, for the viewer: the throttle it orders, as the dash shows a throttle. */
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
    const char *status = "/dev/tmr/guidance.tmr/status";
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
    uint32_t refused_seen = 0;  /* the protected lander's ticks without an answer, at its last message */

    while ((opt = getopt(argc, argv, "c:s:P:B:H:j:k:T:K")) != -1) {
        switch (opt) {
        case 'c':
            caption = optarg;
            break;
        case 'K':
            kept = 1;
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
        case 'H':
            hold_ms = strtoul(optarg, NULL, 10);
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
        default:
            fprintf(stderr, "usage: dash [-c <caption>] [-s <status file>] [-P <proxy log>] [-B <service log>] [-H <ms>] "
                            "[-j <stream file>|-] [-k <scene>:<of>:<seed>] [-T <title>] [-K]\n");
            return 2;
        }
    }
    vf_setup("lander");
    if (stream != NULL) {
        if (vf_open(stream) != 0) {
            fprintf(stderr, "dash: %s: %s\n", stream, strerror(errno));
            return 1;
        }
        picture = strcmp(stream, "-") != 0;
        the_caption = caption;
        t0_ms = now_ms();
        vf_scene(scene, of, seed, caption, title);
    }
    att = name_attach(NULL, "dash", 0);
    if (att == NULL) {
        fprintf(stderr, "dash: name_attach(dash): %s\n", strerror(errno));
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
            dash_msg_t    m;
        } rx;
        struct _msg_info info;
        uint64_t timeout = 50000000u; /* look at the group and the logs at least this often */
        uint64_t t;
        rcvid_t rcvid;

        (void)TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, NULL, &timeout, NULL);
        rcvid = MsgReceive(att->chid, &rx, sizeof rx, &info);
        if (rcvid > 0) {
            if (info.msglen >= (int64_t)sizeof rx.m && rx.m.type == DASH_MSG_TYPE && rx.m.index < 2) {
                lander[rx.m.index].seen = 1;
                lander[rx.m.index].m = rx.m;
                (void)MsgReply(rcvid, EOK, NULL, 0);
                if (vf_on()) {
                    if (rx.m.index == 1) {
                        /* The protected lander had an answer for this tick unless its count of ticks without
                         * one went up. */
                        vf_client_tick(rx.m.tick, rx.m.refused == refused_seen);
                        refused_seen = rx.m.refused;
                    }
                    look(status);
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
            look(status);
            tail(0, blog);
            tail(1, plog);
            if (picture) {
                draw(caption);
            }
            last_draw = t;
        }
        if (lander[0].seen && lander[1].seen && lander[0].m.outcome != OUTCOME_FLYING
            && lander[1].m.outcome != OUTCOME_FLYING) {
            if (down_since == 0) {
                down_since = t;
            } else if (t - down_since >= hold_ms) {
                break;
            }
        }
    }
    look(status);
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
