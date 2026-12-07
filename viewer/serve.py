#!/usr/bin/env python3
"""The graphical viewer's server, on the build host (PLAN.md 6.11). Python standard library only.

    viewer/serve.py live lander|pump [--port N] [--seed N] [--scenes "1 2"] [--tag T]
    viewer/serve.py replay [<stream.jsonl[.gz]>] [--demo lander|pump] [--port N]

live    runs make demo or make demo-pump on the VM (scripts/demo.sh or scripts/demo_pump.sh with
        DEMO_VIEW=1, so it takes the VM's lock like any other run) and hands the page each line of the
        stream as it arrives. The stream is kept beside the run's record, as make demo keeps it:
        reports/demo[-pump]-<date>[-<tag>].jsonl.gz.
replay  serves a stream that was saved, from the start. With no file named: the newest stream in
        reports/, by the time of its run (viewer/newest.py), of either demo or of the one --demo names.
        It says which file it took and how to choose another.

The page is viewer/index.html, at http://127.0.0.1:<port>/ (default port 8642). The server listens on
127.0.0.1 only. It computes nothing for the page: it passes the stream's lines on as they are, and says
whether they are live or a replay and from which file.

    GET /            the page
    GET /info        {"mode": "LIVE" | "REPLAY", "file": <stream file name>, "done": <bool>}
    GET /stream?from=N
                     the stream's lines from line N on, one JSON object a line. Live, it waits up to a
                     second for a line when there is none yet.
"""
import argparse
import datetime
import gzip
import http.server
import json
import os
import subprocess
import sys
import threading
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import newest  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PAGE = os.path.join(ROOT, "viewer", "index.html")


class Stream:
    """The lines of one stream, as far as they have come, and whether more will come."""

    def __init__(self, mode, name):
        self.mode = mode
        self.name = name
        self.lines = []
        self.done = False
        self.cond = threading.Condition()

    def add(self, line):
        with self.cond:
            self.lines.append(line)
            self.cond.notify_all()

    def finish(self):
        with self.cond:
            self.done = True
            self.cond.notify_all()

    def since(self, n, wait):
        with self.cond:
            if wait and n >= len(self.lines) and not self.done:
                self.cond.wait(timeout=1.0)
            return self.lines[n:], self.done


def read_stream(path):
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", encoding="utf-8", errors="replace") as f:
        return [l.rstrip("\n") for l in f if l.startswith("{")]


def run_live(stream, demo, args):
    script = os.path.join(ROOT, "scripts", "demo.sh" if demo == "lander" else "demo_pump.sh")
    env = dict(os.environ, DEMO_VIEW="1")
    if args.seed:
        env["DEMO_SEED"] = str(args.seed)
    if args.scenes:
        env["DEMO_SCENES"] = args.scenes
    if args.tag:
        env["TMR_REPORT_TAG"] = args.tag
    proc = subprocess.Popen(["bash", script], cwd=ROOT, env=env, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL,
                            text=True, encoding="utf-8", errors="replace", bufsize=1)
    for line in proc.stdout:
        line = line.rstrip("\n")
        if line.startswith("{"):
            stream.add(line)
        elif line.strip():
            print("demo: " + line, file=sys.stderr)
    rc = proc.wait()
    print("serve: the demo ended with status %d; the page keeps its last frame" % rc, file=sys.stderr)
    stream.finish()


def handler_for(stream):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *a):
            pass

        def send(self, code, ctype, body):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            url = urllib.parse.urlparse(self.path)
            if url.path in ("/", "/index.html"):
                with open(PAGE, "rb") as f:
                    self.send(200, "text/html; charset=utf-8", f.read())
            elif url.path == "/info":
                body = json.dumps({"mode": stream.mode, "file": stream.name, "done": stream.done})
                self.send(200, "application/json", body.encode())
            elif url.path == "/stream":
                q = urllib.parse.parse_qs(url.query)
                n = int(q.get("from", ["0"])[0])
                lines, done = stream.since(n, stream.mode == "LIVE")
                body = "".join(l + "\n" for l in lines)
                self.send(200, "application/x-ndjson; charset=utf-8", body.encode())
            else:
                self.send(404, "text/plain", b"not found\n")

    return Handler


def main():
    ap = argparse.ArgumentParser(description="the demos' graphical viewer, on the build host")
    sub = ap.add_subparsers(dest="cmd", required=True)
    lv = sub.add_parser("live", help="run a demo on the VM and show it")
    lv.add_argument("demo", choices=["lander", "pump"])
    lv.add_argument("--seed", type=int)
    lv.add_argument("--scenes")
    lv.add_argument("--tag")
    rp = sub.add_parser("replay", help="show a saved stream")
    rp.add_argument("file", nargs="?")
    rp.add_argument("--demo", choices=["lander", "pump"])
    for p in (lv, rp):
        p.add_argument("--port", type=int, default=8642)
    args = ap.parse_args()

    if args.cmd == "replay":
        if args.file is None:
            args.file = newest.newest(os.path.join(ROOT, "reports"), args.demo or "any")
            if args.file is None:
                print("viewer: no saved stream%s in reports/ (demo[-pump]-<date>[-<tag>].jsonl.gz); "
                      "make view or make view-pump saves one" % (" of the " + args.demo if args.demo else ""),
                      file=sys.stderr)
                sys.exit(2)
            which = newest.demo_of(args.file)
            print("viewer: replaying %s, the newest %s in reports/" % (
                os.path.relpath(args.file), "stream of the " + which if args.demo else "stream (the " + which + ")"),
                file=sys.stderr)
            print("viewer: to choose:  make view-replay DEMO=lander  |  make view-replay DEMO=pump  |  "
                  "make view-replay STREAM=<file>", file=sys.stderr)
        elif args.demo:
            print("viewer: --demo is ignored when a file is named", file=sys.stderr)
        stream = Stream("REPLAY", os.path.basename(args.file))
        for l in read_stream(args.file):
            stream.add(l)
        stream.finish()
    else:
        day = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
        tag = os.environ.get("TMR_REPORT_TAG") if args.tag is None else args.tag
        name = "demo%s-%s%s.jsonl.gz" % ("" if args.demo == "lander" else "-pump", day, "-" + tag if tag else "")
        args.tag = tag
        stream = Stream("LIVE", name)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), handler_for(stream))
    server.daemon_threads = True
    print("viewer: http://127.0.0.1:%d/  (%s %s)" % (args.port, stream.mode, stream.name), file=sys.stderr)
    if args.cmd == "live":
        threading.Thread(target=run_live, args=(stream, args.demo, args), daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
