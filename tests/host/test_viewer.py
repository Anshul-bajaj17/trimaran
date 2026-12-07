#!/usr/bin/env python3
"""make viewer-test: the graphical viewer against the record of the run it replays (PLAN.md 6.11).

    tests/host/test_viewer.py <record.txt> [<stream.jsonl.gz>]

The record is what make demo or make demo-pump saved (reports/demo[-pump]-<date>[-<tag>].txt), and the
stream the one saved beside it (the same name, .jsonl.gz). For every scene of the record the page is
loaded in a headless browser on the scene's last frame (viewer/headless.py), and what it drew is read
back, by key. The page shows fewer things than the dash (the viewer's briefs); this checks what it still
shows. Passes when, for every scene:

  - the header says "Scene <n> of <m>" and "seed <s>", with the scene and seed of the record, and
    "replay of" the stream's file name
  - each side's outcome is the record's: for the lander SOFT LANDING, HARD LANDING or CRASHED with the
    touchdown speed in tenths of a metre a second, rounded; for the pump DELIVERED AS PRESCRIBED,
    UNDER-INFUSION, OVER-INFUSION or STOPPED WITH ALARM
  - each side's count of wrong answers is the record's (the clients' last lines)
  - the replicas' boxes agree with the group's mode in the proxy's last statistics line: all three in
    service for TRIPLEX, one out for DUPLEX, the SAFE_STOP box for SAFE_STOP
  - the service box's word is the dash's, in the stream's last frame
  - the proxy's box is drawn exactly when the dash has a word for the proxy, and agrees with that word
    (the lander's page also draws the word, the pump's the box alone): in the last frame, in the first frame in which the proxy is KILLED and in the first in which it is
    TAKING BACK the state (the lander's fifth scene, where the proxy is killed and started again)
  - the proxy's box stands in every scene of both demos (decision 52, item b), and in the last frame it
    says what the record gives: RESTARTED after a take-over that was completed, SAFE STOP after one
    that ended in SAFE_STOP, and RUNNING in a scene where the proxy was not killed

and when the drawing is in order: in the scene's last frame and in its first frame of each of a vote
with an answer outvoted or late, a resync installing the state, a scrub that found a replica and
SAFE_STOP, no text is under 18 px, no two texts overlap, no text leaves its box or the margins
(x 40 to 1790) and no fault label crosses a fault line.

The expected values are worked out from the record here; none is taken from the stream. The stream is
read only to find the frames of the layout check.
"""
import gzip
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
passed = failed = 0


def check(what, ok, got=None):
    global passed, failed
    if ok:
        passed += 1
        print("  ok:   " + what)
    else:
        failed += 1
        print("  FAIL: " + what + ("" if got is None else ": the page drew %r" % (got,)))


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


def tenths(mmps):
    t = (abs(int(mmps)) + 50) // 100
    return "%d.%d" % (t // 10, t % 10)


def ml(ul):
    t = (abs(int(ul)) + 50) // 100
    return "%s%d.%d" % ("-" if int(ul) < 0 else "", t // 10, t % 10)


def scenes_of(record):
    """The record, cut into its scenes: each from its fault plan line to the next."""
    lines = open(record, encoding="utf-8", errors="replace").read().splitlines()
    head = lines[0]
    demo = "pump" if head.startswith("demo-pump:") else "lander"
    seeds = dict(re.findall(r"(\d+):(\d+)", head.split("seeds=")[1].split("(")[0]))
    plan = "pumpctl: " if demo == "pump" else "faultctl: "
    out, cur, last_key = [], None, None
    for l in lines[1:]:
        m = re.match(re.escape(plan) + r"seed=(\d+) scene=(\d+)", l)
        m5 = re.match(r"demo: scene=(\d+) seed=(\d+) ", l)   # a scene with no fault plan: the lander's fifth
        if m or m5:
            key = (m.group(1), m.group(2)) if m else (m5.group(2), m5.group(1))
            if key != last_key:
                cur = {"seed": key[0], "scene": key[1], "lines": []}
                out.append(cur)
                last_key = key
            continue
        if cur is not None:
            cur["lines"].append(l)
    return demo, seeds, out


def expect(demo, sc):
    prog, client = ("dose_svc", "pump_sim") if demo == "pump" else ("guidance_svc", "lander_sim")
    group = "dose" if demo == "pump" else "guidance"
    e = {}
    for l in sc["lines"]:
        if l.startswith(client + ": service=%s.single " % group):
            e["l"] = kv(l)
        elif l.startswith(client + ": service=%s.tmr " % group):
            e["r"] = kv(l)
        elif l.startswith("restarter: restarted"):
            e["single"] = int(re.search(r"restarted \S+ (\d+) times", l).group(1))
        elif l.startswith("tmr_proxy: stats "):
            e["stats"] = kv(l)
        elif l.startswith("tmr_proxy: takeover completed"):
            e["proxy"] = "RESTARTED"
        elif l.startswith("tmr_proxy: takeover: verdict=safe_stop"):
            e["proxy"] = "SAFE STOP"
    e["inj_l"] = sum(1 for l in sc["lines"] if l.startswith("%s: %s.single fault seed=" % (prog, group)))
    e["inj_r"] = sum(1 for l in sc["lines"] if re.match(r"%s: %s\.tmr\.r\d\.g\d+ fault seed=" % (prog, group), l))
    return e


def outcome_text(demo, c):
    if demo == "lander":
        word = {"SOFT_LANDING": "SOFT LANDING", "HARD_LANDING": "HARD LANDING", "CRASHED": "CRASHED"}[c["landing"]]
        return "%s at %s m/s" % (word, tenths(c["touchdown_mmps"]))
    return {"DELIVERED_AS_PRESCRIBED": "DELIVERED AS PRESCRIBED", "UNDER_INFUSION": "UNDER-INFUSION",
            "OVER_INFUSION": "OVER-INFUSION", "STOPPED_WITH_ALARM": "STOPPED WITH ALARM"}[c["outcome"]]


def special_frames(stream, scene):
    """The frame numbers in a scene of the first vote with an answer outvoted or late, the first resync
    installing, the first scrub that found a replica and the first SAFE_STOP."""
    opener = gzip.open if stream.endswith(".gz") else open
    found, cur = {}, None
    with opener(stream, "rt", encoding="utf-8", errors="replace") as f:
        for l in f:
            if not l.startswith("{"):
                continue
            r = json.loads(l)
            if r.get("t") == "scene":
                cur = str(r["scene"])
            if r.get("t") != "frame" or cur != scene:
                continue
            what = []
            if any(a["state"] in ("outvoted", "late") for v in r.get("votes") or [] for a in v["ans"]):
                what.append("vote")
            if (r.get("resync") or {}).get("step") == "install":
                what.append("resync")
            if (r.get("scrub") or {}).get("found"):
                what.append("scrub")
            if (r.get("texts", {}).get("grp.mode") or [""])[0].strip() == "SAFE_STOP":
                what.append("SAFE_STOP")
            pw = (r.get("texts", {}).get("proxy.state") or [""])[0].strip()
            if pw in ("KILLED", "TAKING BACK"):
                what.append("proxy " + pw)
            for w in what:
                found.setdefault(w, r["n"])
    return found


def frame_n(stream, scene, at):
    """Frame `at` of a scene, as the stream has it."""
    opener = gzip.open if stream.endswith(".gz") else open
    cur = None
    with opener(stream, "rt", encoding="utf-8", errors="replace") as f:
        for l in f:
            if l.startswith("{"):
                r = json.loads(l)
                if r.get("t") == "scene":
                    cur = str(r["scene"])
                elif r.get("t") == "frame" and cur == scene and r.get("n") == at:
                    return r
    return {}


def check_waiting(what, demo, fr, d):
    """A client waiting on the hung restart-only service is said to be waiting (seventh brief's answers)."""
    t, n = fr.get("texts", {}), fr.get("nums", {})
    w = lambda k: (t.get(k) or [""])[0].strip()
    if demo == "lander":
        want = w("svc.state") == "NOT ANSWERING" and w("l.law") == "GUIDANCE" and not n.get("l.outcome", 0)
        label = "waiting for guidance"
    else:
        want = w("svc.state") == "NOT ANSWERING" and bool(n.get("l.running", 0))
        label = "waiting for the dose service"
    check("%s: %r shown exactly when the client waits on the hung service (%s)" % (what, label, want),
          (d.get("l.waiting") == label) == want, d.get("l.waiting"))


def scrub_slot(stream, scene, at):
    """The replica the scrub of frame `at` found."""
    opener = gzip.open if stream.endswith(".gz") else open
    cur = None
    with opener(stream, "rt", encoding="utf-8", errors="replace") as f:
        for l in f:
            if l.startswith("{"):
                r = json.loads(l)
                if r.get("t") == "scene":
                    cur = str(r["scene"])
                elif r.get("t") == "frame" and cur == scene and r.get("n") == at:
                    return (r.get("scrub") or {}).get("slot")
    return None


# The restart-only service's box, from the dash's word (the viewer's seventh brief, fix 5).
SERVICE_BOX = {"RUNNING": "in", "RESTARTED": "caution", "NOT ANSWERING": "down", "CRASHED": "out", "STARTING": "out"}


# The proxy's box, from the dash's word (the viewer's eighth brief; NOT RUNNING, decision 52 item b).
PROXY_BOX = {"RUNNING": "in", "KILLED": "out", "TAKING BACK": "caution", "RESTARTED": "caution", "SAFE STOP": "down",
             "NOT RUNNING": "out"}


def proxy_drawn(demo, d, w):
    """The proxy's box agrees with the word w; on the lander's page the word is drawn too."""
    return d.get("box.proxy") == PROXY_BOX.get(w) and (demo == "pump" or d.get("proxy.state") == w)


def check_proxy(what, demo, fr, d):
    """The proxy's box is drawn exactly when the dash has a word for the proxy, and agrees with the word."""
    w = (fr.get("texts", {}).get("proxy.state") or [""])[0].strip()
    if not w:
        check("%s: no box for the proxy, as the dash has no word for it" % what, "box.proxy" not in d, d.get("box.proxy"))
    else:
        check("%s: proxy box %s for %r%s" % (what, PROXY_BOX.get(w), w, ", and the word beside it" if demo == "lander" else ""),
              proxy_drawn(demo, d, w), (d.get("box.proxy"), d.get("proxy.state")))


def last_frame(stream, scene):
    opener = gzip.open if stream.endswith(".gz") else open
    cur, last = None, {}
    with opener(stream, "rt", encoding="utf-8", errors="replace") as f:
        for l in f:
            if l.startswith("{"):
                r = json.loads(l)
                if r.get("t") == "scene":
                    cur = str(r["scene"])
                elif r.get("t") == "frame" and cur == scene:
                    last = r
    return last


def overlap(a, b, slack=1.0):
    return (a[0] + slack < b[0] + b[2] and b[0] + slack < a[0] + a[2] and
            a[1] + slack < b[1] + b[3] and b[1] + slack < a[1] + a[3])


def inside(a, b, slack=1.0):
    return (a[0] >= b[0] - slack and a[1] >= b[1] - slack and
            a[0] + a[2] <= b[0] + b[2] + slack and a[1] + a[3] <= b[1] + b[3] + slack)


def check_service(what, d):
    """The service box and the service word agree."""
    w = d.get("svc.state")
    check("%s: service box %s for %r" % (what, SERVICE_BOX.get(w), w),
          w in SERVICE_BOX and d.get("box.svc") == SERVICE_BOX[w], d.get("box.svc"))


def check_layout(what, lay):
    texts = [t for t in lay["texts"] if t["s"].strip()]
    small = [t["s"] for t in texts if t["size"] < 18]
    check("%s: no text under 18 px" % what, not small, small)
    out = [(t["s"], t["in"]) for t in texts if t["in"] not in lay["boxes"] or not inside(t["box"], lay["boxes"][t["in"]])]
    check("%s: no text leaves its box" % what, not out, out)
    both = [(a["s"], b["s"]) for i, a in enumerate(texts) for b in texts[i + 1:] if overlap(a["box"], b["box"])]
    check("%s: no two texts overlap" % what, not both, both)
    past = [t["s"] for t in texts if t["box"][0] < 40 - 1 or t["box"][0] + t["box"][2] > 1790 + 1]
    check("%s: no text past the margins (x 40 to 1790)" % what, not past, past)
    faults = [t for t in texts if t["key"].startswith("fault.")]
    cross = [t["s"] for t in faults for l in lay.get("lines", []) if overlap(t["box"], l["box"], 0)]
    check("%s: no fault label crosses a fault line" % what, not cross, cross)


def dump(stream, n, at):
    r = subprocess.run([sys.executable, os.path.join(ROOT, "viewer", "headless.py"), "dump", stream, n, str(at)],
                       capture_output=True, text=True)
    return r


def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    record = sys.argv[1]
    stream = sys.argv[2] if len(sys.argv) > 2 else re.sub(r"\.txt$", ".jsonl.gz", record)
    demo, seeds, scenes = scenes_of(record)
    print("viewer-test: %s against %s, %d scenes" % (os.path.basename(stream), os.path.basename(record), len(scenes)))
    for sc in scenes:
        n, seed = sc["scene"], sc["seed"]
        print("== scene %s, seed %s ==" % (n, seed))
        r = dump(stream, n, "end")
        if r.returncode == 2:
            print(r.stderr.strip())
            print("viewer-test: CANNOT RUN")
            return 2
        if r.returncode != 0:
            check("the page drew scene %s" % n, False, r.stderr.strip())
            continue
        got = json.loads(r.stdout)
        d = got["drawn"]
        check_layout("last frame", got["layout"])
        check_service("last frame", d)
        check_waiting("last frame", demo, last_frame(stream, n), d)
        check_proxy("last frame", demo, last_frame(stream, n), d)
        for what, at in sorted(special_frames(stream, n).items(), key=lambda x: x[1]):
            rs = dump(stream, n, at)
            if rs.returncode != 0:
                check("the page drew the %s frame %d" % (what, at), False, rs.stderr.strip())
                continue
            gs = json.loads(rs.stdout)
            check_layout("%s frame %d" % (what, at), gs["layout"])
            check_service("%s frame %d" % (what, at), gs["drawn"])
            check_waiting("%s frame %d" % (what, at), demo, frame_n(stream, n, at), gs["drawn"])
            check_proxy("%s frame %d" % (what, at), demo, frame_n(stream, n, at), gs["drawn"])
            if what == "scrub":
                ds, slot = gs["drawn"], scrub_slot(stream, n, at)
                check("scrub frame %d: the bracket under the boxes, for r%s" % (at, slot),
                      ds.get("bracket") == "r%s" % slot, ds.get("bracket"))
                check("scrub frame %d: r%s out of service (dashed)" % (at, slot), ds.get("box.r%s" % slot) == "out",
                      ds.get("box.r%s" % slot))
        e = expect(demo, sc)
        check("the seed of the record is the demo's for scene %s (%s)" % (n, seed), seeds.get(n) == seed)
        of = 5 if demo == "pump" or "5" in seeds else 4
        check("header Scene %s of %d" % (n, of), d.get("scene") == "Scene %s of %d" % (n, of), d.get("scene"))
        check("header seed %s" % seed, d.get("seed") == "seed " + seed, d.get("seed"))
        check("a title", bool(d.get("title")), d.get("title"))
        check("replay of the file", d.get("mode") == "replay of " + os.path.basename(stream), d.get("mode"))
        for side in ("l", "r"):
            c = e[side]
            want = outcome_text(demo, c)
            check("%s outcome %r" % (side, want), d.get(side + ".outcome") == want, d.get(side + ".outcome"))
            check("%s wrong answers %s" % (side, c["wrong"]), d.get(side + ".wrong") == str(int(c["wrong"])),
                  d.get(side + ".wrong"))
        mode = e["stats"]["mode"]
        boxes = [d.get("box.r%d" % i) for i in range(3)]
        if mode == "TRIPLEX":
            check("TRIPLEX: the three replicas in service", boxes == ["in", "in", "in"], boxes)
        elif mode == "DUPLEX":
            check("DUPLEX: one replica out", sorted(boxes) != ["in", "in", "in"] and boxes.count("in") == 2, boxes)
        check("SAFE_STOP shown when the group is in SAFE_STOP" if mode == "SAFE_STOP" else "no SAFE_STOP",
              (d.get("grp.mode") == "SAFE_STOP") == (mode == "SAFE_STOP"), d.get("grp.mode"))
        last = last_frame(stream, n)
        svc = (last.get("texts", {}).get("svc.state") or [""])[0].strip()
        check("service box says %r, as the dash" % svc, d.get("svc.state") == svc and svc != "", d.get("svc.state"))
        px = e.get("proxy", "RUNNING")
        check("the proxy's box stands in this scene, for %r, as the record gives" % px,
              proxy_drawn(demo, d, px), (d.get("box.proxy"), d.get("proxy.state")))
    print("viewer-test: %d passed, %d failed" % (passed, failed))
    print("viewer-test %s" % ("PASS" if failed == 0 else "FAIL"))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
