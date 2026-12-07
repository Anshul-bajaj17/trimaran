/*
 * Host unit test for the viewer's stream (demo/viewer_feed.c, PLAN.md 6.11):
 * that what a frame says about each request, each resync and each scrub is
 * what the proxy's lines and the status device say, and that the JSON is quoted.
 */
#include "test.h"
#include "viewer_feed.h"

#include <stdio.h>
#include <string.h>

static void status(const char *s0, unsigned g0, const char *s1, unsigned g1, const char *s2, unsigned g2,
                   const char *mode)
{
    char l[64];

    snprintf(l, sizeof l, "mode=%s", mode);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.0.state=%s", s0);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.0.gen=%u", g0);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.1.state=%s", s1);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.1.gen=%u", g1);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.2.state=%s", s2);
    vf_status_line(l);
    snprintf(l, sizeof l, "replica.2.gen=%u", g2);
    vf_status_line(l);
    vf_status_line("resync_step=idle");
    vf_status_done();
}

static char ev[4][100];
static int eva[4];

static const char *frame(void)
{
    vf_frame_begin("tick", 1, 0, 0);
    vf_text("cnt.r.5", "      0", 1);
    vf_text("q\"uote", "a \"b\" \\c", 4);
    vf_num("r.alt_mm", 12345);
    vf_frame_end(ev, eva, 4);
    return vf_last_line();
}

/* has <frame> <text>: the frame holds the text */
#define HAS(f, s) T_CHECK(strstr((f), (s)) != NULL)
#define HASNT(f, s) T_CHECK(strstr((f), (s)) == NULL)

int main(void)
{
    const char *f;

    vf_use_buffer(1);
    vf_setup("lander");

    /* A frame is one JSON object with the texts keyed and quoted. */
    status("HEALTHY", 1, "HEALTHY", 1, "HEALTHY", 1, "TRIPLEX");
    status("HEALTHY", 1, "HEALTHY", 1, "HEALTHY", 1, "TRIPLEX");
    snprintf(ev[3], sizeof ev[3], "r0 out of the vote: it crashed");
    eva[3] = 4;
    f = frame();
    T_CHECK(f[0] == '{' && f[strlen(f) - 1] == '}');
    HAS(f, "\"t\":\"frame\"");
    HAS(f, "\"cnt.r.5\":[\"      0\",\"bold\"]");
    HAS(f, "\"q\\\"uote\":[\"a \\\"b\\\" \\\\c\",\"red\"]");
    HAS(f, "\"nums\":{\"r.alt_mm\":12345}");
    HAS(f, "[\"r0 out of the vote: it crashed\",\"red\"]");
    HAS(f, "\"mode\":\"TRIPLEX\"");
    HAS(f, "\"resync\":null");

    /* A request the client had an answer for: every voting replica was asked, none was taken out. */
    vf_client_tick(10, 1);
    f = frame();
    HAS(f, "{\"seq\":10,\"result\":\"answered\",\"no_majority\":0,\"ans\":[{\"slot\":0,\"gen\":1,\"state\":\"asked\"}");
    HAS(f, "{\"slot\":2,\"gen\":1,\"state\":\"asked\"}");
    HASNT(f, "\"value\"");
    HASNT(f, "\"answer\"");

    /* The proxy outvotes slot 0 at request 11: outvoted, by the proxy's line; the others stay asked. */
    vf_client_tick(11, 1);
    T_CHECK(vf_proxy_line("tmr_proxy: fault: slot=0 gen=1 pid=7 kind=mismatch seq=11 state=FAULTY masked=yes mode=DUPLEX")
            == 1);
    f = frame();
    HAS(f, "{\"seq\":11,\"result\":\"answered\"");
    HAS(f, "{\"slot\":0,\"gen\":1,\"state\":\"outvoted\"}");
    HAS(f, "{\"slot\":1,\"gen\":1,\"state\":\"asked\"}");

    /* Slot 0 is out: the next request goes to two; a hang in slot 1 is late, by the proxy's line. */
    status("DOWN", 1, "HEALTHY", 1, "HEALTHY", 1, "DUPLEX");
    status("RESTARTING", 2, "HEALTHY", 1, "HEALTHY", 1, "DUPLEX");
    T_CHECK(vf_proxy_line("tmr_proxy: suspect: slot=1 gen=1 seq=12") == 1);
    f = frame();
    HAS(f, "{\"seq\":12,\"result\":\"pending\",\"no_majority\":0,\"ans\":[{\"slot\":0,\"gen\":2,\"state\":\"none\"}");
    HAS(f, "{\"slot\":1,\"gen\":1,\"state\":\"suspect\"}");
    HAS(f, "{\"slot\":2,\"gen\":1,\"state\":\"asked\"}");
    T_CHECK(vf_proxy_line("tmr_proxy: fault: slot=1 gen=1 pid=8 kind=timeout seq=12 state=FAULTY masked=no mode=SAFE_STOP")
            == 1);
    T_CHECK(vf_proxy_line("tmr_proxy: no majority: seq=12 refused with EIO") == 1);
    vf_client_tick(12, 0);
    f = frame();
    HAS(f, "{\"seq\":12,\"result\":\"refused\",\"no_majority\":1");
    HAS(f, "{\"slot\":1,\"gen\":1,\"state\":\"late\"}");

    /* A crash with a send error in its kind: the kind has blanks, the seq is still found. */
    T_CHECK(vf_proxy_line("tmr_proxy: fault: slot=2 gen=1 pid=9 kind=send_error(No such process) seq=12 state=FAULTY "
                          "masked=no mode=SAFE_STOP")
            == 1);
    f = frame();
    HAS(f, "{\"slot\":2,\"gen\":1,\"state\":\"crashed\"");

    /* Only the last six requests are in a frame. */
    for (unsigned t = 13; t < 21; t++) {
        vf_client_tick(t, 0);
    }
    f = frame();
    HASNT(f, "\"seq\":14,");
    HAS(f, "\"seq\":15,");
    HAS(f, "\"seq\":20,");

    /* A resync, step by step, with the digests of the two healthy replicas and of the new one. */
    T_CHECK(vf_proxy_line("tmr_proxy: resync: slot=0 gen=2 step=drain intake closed") == 1);
    f = frame();
    HAS(f, "\"resync\":{\"slot\":0,\"gen\":2,\"step\":\"drain\",\"donors\":[]");
    T_CHECK(vf_proxy_line("tmr_proxy: resync: slot=0 gen=2 step=snapshot from slots 1 and 2") == 1);
    T_CHECK(vf_proxy_line("tmr_proxy: resync: slot=0 gen=2 step=install bytes=16 digest=de0c957eaf1f818c from slot=1 "
                          "bytes=16 digest=de0c957eaf1f818c and slot=2 bytes=16 digest=de0c957eaf1f818c")
            == 1);
    f = frame();
    HAS(f, "\"step\":\"install\",\"donors\":[{\"slot\":1,\"bytes\":16,\"digest\":\"de0c957e\"},{\"slot\":2,\"bytes\":16,"
           "\"digest\":\"de0c957e\"}],\"bytes\":16,\"digest\":\"\"");
    T_CHECK(vf_proxy_line("tmr_proxy: resync: slot=0 gen=2 step=verify") == 1);
    T_CHECK(vf_proxy_line("tmr_proxy: resync completed: slot=0 gen=2 bytes=16 digest=de0c957eaf1f818c state=HEALTHY "
                          "mode=TRIPLEX")
            == 1);
    f = frame();
    HAS(f, "\"step\":\"completed\"");
    HAS(f, "\"bytes\":16,\"digest\":\"de0c957e\"");

    /* Scrubs: three equal states are counted on the status device and logged by nobody; one that finds
     * a replica says which, with the digests. */
    status("HEALTHY", 2, "HEALTHY", 1, "HEALTHY", 1, "TRIPLEX");
    f = frame();
    HAS(f, "\"scrub\":{\"every\":0,\"done\":0,\"last\":\"\",\"found\":0}");
    vf_status_line("scrub_every=10");
    vf_status_line("scrubs_completed=3");
    vf_status_done();
    f = frame();
    HAS(f, "\"scrub\":{\"every\":10,\"done\":3,\"last\":\"scrub 3: the three replicas' state digests were equal\",\"found\":0}");
    T_CHECK(vf_proxy_line("tmr_proxy: scrub: seq=90 slot=0 holds digest=1111222233334444; slots 1 and 2 hold "
                          "digest=aaaabbbbccccdddd")
            == 1);
    T_CHECK(vf_proxy_line("tmr_proxy: fault: slot=0 gen=1 pid=7 kind=scrub_digest seq=90 state=FAULTY masked=yes "
                          "mode=DUPLEX")
            == 1);
    f = frame();
    HAS(f, "\"last\":\"scrub at request 90: r0's state digest 11112222 differs from r1 and r2, aaaabbbb\",\"found\":1,"
           "\"seq\":90,\"slot\":0,\"a\":1,\"b\":2,\"odd\":\"11112222\",\"pair\":\"aaaabbbb\"}");
    HASNT(f, "\"seq\":90,\"result\""); /* a scrub's seq is not a request of the client's */

    /* The scene and event lines. */
    vf_scene(2, 4, 8, "Scene 2 of 4  seed 8  A bit flips", "One flipped bit");
    HAS(vf_last_line(), "{\"t\":\"scene\",\"demo\":\"lander\",\"scene\":2,\"of\":4,\"seed\":8,\"caption\":\"Scene 2 of 4  seed 8  A bit flips\",\"title\":\"One flipped bit\"}");
    vf_event("r0 restarting, generation 2", 3);
    HAS(vf_last_line(), "{\"t\":\"event\",\"text\":\"r0 restarting, generation 2\",\"attr\":\"yellow\"}");
    /* An event with its type, slot and tick; the type is for that event only. */
    vf_event_type("fault.flip", 0, 64);
    vf_event("r0: fault injected at tick 64: one bit of its state flipped", 4);
    HAS(vf_last_line(), "\"attr\":\"red\",\"type\":\"fault.flip\",\"slot\":0,\"tick\":64}");
    vf_event("r0 restarting, generation 2", 3);
    HASNT(vf_last_line(), "\"type\"");
    return t_report("test_feed");
}
