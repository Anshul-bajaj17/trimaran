#!/usr/bin/env python3
"""make viewer-test, live mode: the viewer opened before the stream's first line (PLAN.md 6.11).

    tests/host/test_viewer_live.py <record.txt> [<stream.jsonl.gz>]

make view and make view-pump open the page while the demo on the VM is still starting, so the page's
first frames come before the stream has a line. This stands in for viewer/serve.py live: it serves the
page and answers /info with mode LIVE, but the page's first ask for the stream gets no answer, as from a
server that is not serving it yet. The page waits and asks again, and meanwhile its frames run with no
line. The second ask gets the saved stream's lines, and once they are handed over the stand-in says the
stream is done. (The browser runs on virtual time, which stands still while a request is out; the
unanswered ask is what gives the page time with no line.)
The page is loaded in a headless browser (the one viewer/headless.py finds), and what it drew is read
back from its text, by key. Passes when the page draws the stream's last scene:

  - the header says "Scene <n> of <m>" and "seed <s>", with the last scene and seed of the record, and
    "live: " and the stream's file name
  - a title
  - each side's outcome and count of wrong answers are the record's, worked out as tests/host/test_viewer.py
    works them out

Ends 0 when every check passes, 2 when there is no browser, 1 otherwise.
"""
import html
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.parse
import gzip

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "viewer"))
import test_viewer as tv  # noqa: E402
import headless  # noqa: E402

passed = failed = 0


def check(what, ok, got=None):
    global passed, failed
    if ok:
        passed += 1
        print("  ok:   " + what)
    else:
        failed += 1
        print("  FAIL: " + what + ("" if got is None else ": the page drew %r" % (got,)))


class StandIn:
    """viewer/serve.py live, as the page sees it, with the stream held back until the page has asked once."""

    def __init__(self, stream):
        opener = gzip.open if stream.endswith(".gz") else open
        with opener(stream, "rt", encoding="utf-8") as f:
            self.lines = [l for l in f.read().split("\n") if l.startswith("{")]
        self.file = os.path.basename(stream)
        self.page = open(os.path.join(ROOT, "viewer", "index.html"), "rb").read()
        self.asked = 0
        self.released = False
        self.delivered = False
        me = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def send(self, body, ctype):
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                u = urllib.parse.urlparse(self.path)
                if u.path == "/":
                    self.send(me.page, "text/html; charset=utf-8")
                elif u.path == "/info":
                    self.send(json.dumps({"mode": "LIVE", "file": me.file, "done": me.delivered}).encode(),
                              "application/json")
                elif u.path == "/stream":
                    n = int(urllib.parse.parse_qs(u.query).get("from", ["0"])[0])
                    if not me.released:
                        # the first ask gets no answer at all, as from a server that is not serving the stream
                        # yet: the page waits and asks again, and its frames go on meanwhile with no line
                        me.asked += 1
                        me.released = True
                        self.close_connection = True
                        return
                    self.send("".join(l + "\n" for l in me.lines[n:]).encode(), "text/plain; charset=utf-8")
                    if n < len(me.lines):
                        me.delivered = True
                else:
                    self.send_response(404)
                    self.end_headers()

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", headless.free_port()), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self):
        self.server.shutdown()


def sheet_texts(dom):
    """Every text of the sheet in the order the page drew it: [(key or None, text)]."""
    a = dom.find('<svg id="sheet"')
    sheet = dom[a:dom.find("</svg>", a)] if a >= 0 else ""
    out = []
    for m in re.finditer(r"<text\b([^>]*)>(.*?)</text>", sheet, re.S):
        k = re.search(r'\bdata-key="([^"]+)"', m.group(1))
        out.append((html.unescape(k.group(1)) if k else None,
                    html.unescape(re.sub(r"<[^>]+>", "", m.group(2))).strip()))
    return out


def drawn_texts(dom):
    """What the page drew, by key: {key: text}. Each side's count of wrong answers is drawn as a value after
    the label "wrong answers" (the lander keys the label, the pump does not); it is read as the first number
    with that side's key ("l." or "r.") after the label, and given as "l.wrong" and "r.wrong"."""
    texts = sheet_texts(dom)
    out = {k: t for k, t in texts if k}
    after = False
    for k, t in texts:
        if t == "wrong answers":
            after = True
        elif after and k and k[:2] in ("l.", "r.") and re.fullmatch(r"\d+", t):
            out.setdefault(k[:2] + "wrong", t)
            after = False
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    record = sys.argv[1]
    stream = sys.argv[2] if len(sys.argv) > 2 else re.sub(r"\.txt$", ".jsonl.gz", record)
    exe, windows = headless.browser()
    if exe is None:
        print("viewer-test live: no browser found (chromium, google-chrome, or Chrome or Edge on Windows)")
        return 2
    demo, seeds, scenes = tv.scenes_of(record)
    last = scenes[-1]
    n, seed = last["scene"], last["seed"]
    print("viewer-test live: %s against %s, opened before the first line; last scene %s" %
          (os.path.basename(stream), os.path.basename(record), n))
    srv = StandIn(stream)
    prof = tempfile.mkdtemp(prefix="viewer-profile-",
                            dir="/mnt/c/Users/Public" if windows and os.path.isdir("/mnt/c/Users/Public") else None)
    try:
        args = [exe, "--headless=new", "--disable-gpu", "--hide-scrollbars", "--window-size=1920,1080",
                "--force-device-scale-factor=1", "--virtual-time-budget=8000", "--no-first-run",
                "--user-data-dir=" + (headless.winpath(prof) if windows else prof),
                "--dump-dom", "http://localhost:%d/" % srv.port]
        dom = subprocess.run(args, capture_output=True, text=True, timeout=120).stdout
    finally:
        srv.stop()
        shutil.rmtree(prof, ignore_errors=True)
    check("the page asked for the stream before it had a line", srv.asked >= 1, srv.asked)
    d = drawn_texts(dom)
    of = 5 if demo == "pump" or "5" in seeds else 4
    check("header Scene %s of %d" % (n, of), d.get("scene") == "Scene %s of %d" % (n, of), d.get("scene"))
    check("header seed %s" % seed, d.get("seed") == "seed " + seed, d.get("seed"))
    check("a title", bool(d.get("title")), d.get("title"))
    check("live: the file", d.get("mode") == "live: " + os.path.basename(stream), d.get("mode"))
    e = tv.expect(demo, last)
    for side in ("l", "r"):
        c = e[side]
        want = tv.outcome_text(demo, c)
        check("%s outcome %r" % (side, want), d.get(side + ".outcome") == want, d.get(side + ".outcome"))
        check("%s wrong answers %s" % (side, c["wrong"]), d.get(side + ".wrong") == str(int(c["wrong"])),
              d.get(side + ".wrong"))
    print("viewer-test live: %d passed, %d failed" % (passed, failed))
    print("viewer-test live %s" % ("PASS" if failed == 0 else "FAIL"))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
