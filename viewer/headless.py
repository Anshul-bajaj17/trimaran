#!/usr/bin/env python3
"""Draw the viewer in a headless browser, for the host test and for screenshots (PLAN.md 6.11).

    viewer/headless.py dump <stream> <scene> [<at>]        prints what the page drew, as JSON
    viewer/headless.py shot <stream> <scene> <at> <png>    a 1920x1080 picture of the page

<at> is "end" (the scene's last frame, the default) or a frame number. Starts viewer/serve.py replay on a
free port for the time it takes. The browser is the first of: chromium, chromium-browser, google-chrome
on the PATH; Chrome or Edge on the Windows side of WSL. With none, it says so and ends with status 2.
"""
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WINDOWS = ["/mnt/c/Program Files/Google/Chrome/Application/chrome.exe",
           "/mnt/c/Program Files (x86)/Google/Chrome/Application/chrome.exe",
           "/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
           "/mnt/c/Program Files/Microsoft/Edge/Application/msedge.exe"]


def browser():
    for name in ("chromium", "chromium-browser", "google-chrome"):
        p = shutil.which(name)
        if p:
            return p, False
    for p in WINDOWS:
        if os.path.exists(p):
            return p, True
    return None, False


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def winpath(path):
    return subprocess.run(["wslpath", "-w", path], capture_output=True, text=True, check=True).stdout.strip()


def main():
    if len(sys.argv) < 4 or sys.argv[1] not in ("dump", "shot"):
        print(__doc__, file=sys.stderr)
        return 2
    what, stream, scene = sys.argv[1], sys.argv[2], sys.argv[3]
    at = sys.argv[4] if len(sys.argv) > 4 else "end"
    exe, windows = browser()
    if exe is None:
        print("headless: no browser found (chromium, google-chrome, or Chrome or Edge on Windows)", file=sys.stderr)
        return 2
    port = free_port()
    srv = subprocess.Popen([sys.executable, os.path.join(ROOT, "viewer", "serve.py"), "replay", stream, "--port",
                            str(port)], stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                urllib.request.urlopen("http://127.0.0.1:%d/info" % port, timeout=1).read()
                break
            except OSError:
                time.sleep(0.1)
        url = "http://localhost:%d/?scene=%s&at=%s%s" % (port, scene, at, "&dump=1" if what == "dump" else "")
        prof = tempfile.mkdtemp(prefix="viewer-profile-",
                                dir="/mnt/c/Users/Public" if windows and os.path.isdir("/mnt/c/Users/Public") else None)
        args = [exe, "--headless=new", "--disable-gpu", "--hide-scrollbars", "--window-size=1920,1080",
                "--force-device-scale-factor=1", "--virtual-time-budget=8000", "--no-first-run",
                "--user-data-dir=" + (winpath(prof) if windows else prof)]
        if what == "dump":
            out = subprocess.run(args + ["--dump-dom", url], capture_output=True, text=True, timeout=120).stdout
            a = out.find('<pre id="dump">')
            b = out.find("</pre>", a)
            if a < 0 or b < 0 or b == a + len('<pre id="dump">'):
                print("headless: the page wrote no dump", file=sys.stderr)
                return 1
            import html
            print(html.unescape(out[a + len('<pre id="dump">'):b]))
        else:
            png = os.path.abspath(sys.argv[5])
            tmp = os.path.join(prof, "shot.png")
            subprocess.run(args + ["--screenshot=" + (winpath(tmp) if windows else tmp), url], capture_output=True,
                           timeout=120)
            shutil.copyfile(tmp, png)
            print(png)
        shutil.rmtree(prof, ignore_errors=True)
        return 0
    finally:
        srv.terminate()


if __name__ == "__main__":
    sys.exit(main())
