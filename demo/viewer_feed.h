/*
 * viewer_feed: the stream a dash writes for the graphical viewer (viewer/,
 * PLAN.md 6.11). Pure C11, no QNX headers, so that it is tested on the build
 * host (tests/host/test_feed.c).
 *
 * The stream is one JSON object per line:
 *   {"t":"scene",...}   once, when the dash starts: demo, scene, of, seed, caption
 *   {"t":"event",...}   each line the dash adds to "what the proxy did", with its colour
 *   {"t":"frame",...}   after each tick of either side, after each event, and once at the end:
 *                       every text the dash draws, keyed, with its colour ("texts"); the numbers a
 *                       picture is drawn from ("nums"); the last lines of "what the proxy did"; the
 *                       protected group's recent requests with what the proxy did with each replica
 *                       ("votes"); the resync and the scrub that were seen last
 * The page draws what a frame holds and computes nothing; so every word and number it shows is one
 * this program wrote. Times: "ms" is the time since the dash started, for pacing a replay only, and is
 * never drawn.
 *
 * Where the votes come from, all of it read on the target from the proxy's lines and the status
 * device, and none of it inferred in the page (the replicas' own answers are not read):
 *   - whether the protected client had an answer for the tick ("answered"), or none ("refused")
 *   - a replica the proxy took out at a request (its "fault:" line, by seq), and why: outvoted, late,
 *     crashed; a replica under suspicion ("suspect:", "cleared:"); a request on which no two agreed
 *   - which replicas the request went to ("asked"): those HEALTHY or SUSPECT on the status device at
 *     the read before and at the read after the request was first seen (a replica whose state changed
 *     between the two is left out)
 * The demo's requests are one a tick, sequenced from 1, so the proxy's seq is the client's tick until
 * the first request that is refused; after that the group is in SAFE_STOP and nothing is sequenced.
 */
#ifndef VIEWER_FEED_H
#define VIEWER_FEED_H

#include <stdint.h>
#include <stdio.h>

/* The colours of the dashes, by name, in the order of their attribute numbers. */
extern const char *const vf_attr_name[];

/* Opens the stream: a file, appended to, or "-" for standard output. 0, or -1 with errno. */
int vf_open(const char *path);
int vf_on(void);

/* demo: "lander" or "pump". */
void vf_setup(const char *demo);

void vf_scene(int scene, int of, unsigned long seed, const char *caption, const char *title);
void vf_event(const char *text, int attr);
/* The type of the next event, for the page to name it ("fault.flip", "out.mismatch", "rejoined", ...),
 * with its slot and tick, each -1 when it has none. */
void vf_event_type(const char *type, int slot, long tick);

/* Each line of the status device, at each read; vf_status_done() after the last line of a read. */
void vf_status_line(const char *line);
void vf_status_done(void);
/* Each line of the proxy's log, which carries the replicas' lines too. 1 if it changed the votes, the
 * resync or the scrub in a way a frame should show at once, else 0. */
int vf_proxy_line(const char *line);
/* The protected client's tick: answered or not. */
void vf_client_tick(uint32_t tick, int answered);

/* Building a frame: vf_frame_begin(); vf_text() and vf_num() for what is drawn; vf_frame_end() with the
 * lines of "what the proxy did" as the dash holds them, which writes the frame. */
void vf_frame_begin(const char *why, int side, uint32_t tick, uint64_t ms);
void vf_text(const char *key, const char *text, int attr);
void vf_num(const char *key, long long v);
void vf_frame_end(char events[][100], const int *attr, int n);

/* For the host test: the JSON of the last line written, and a way to write into a buffer instead. */
const char *vf_last_line(void);
void vf_use_buffer(int on);
void vf_reset(void); /* forgets what is known; for the host test, and called by vf_setup() */

#endif
