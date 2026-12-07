#!/usr/bin/env python3
"""Which saved stream is the newest (PLAN.md 6.11). Python standard library only.

    viewer/newest.py [any|lander|pump] [--record] [--dir <reports>]

Prints the newest stream reports/demo[-pump]-<date>[-<tag>].jsonl.gz of that demo, or with --record
the record beside it (.txt). Ends 1 when there is none.

"Newest" is by the time of the run, not by the file's name and not by the file's time alone:

1. the date in the file's name (the UTC day of the run);
2. then, for a file that git has and that is unchanged, the time of the commit that last changed it;
   for any other file the time it was last written.

A file's own time cannot be used for a committed stream: a clone or a checkout writes every file at
the same moment, in the order of their names, so the file that is last by name looks newest. That is
how make view-replay once showed the run at cc9a49c in place of the later one at 06cb7e1.
When two streams are equally new, which a lander and a pump stream of one commit are, the lander's
comes first.
"""
import glob
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NAME = re.compile(r"^demo(-pump)?-(\d{8})(-.*)?\.jsonl\.gz$")


def demo_of(path):
    m = NAME.match(os.path.basename(path))
    if not m:
        return None
    return "pump" if m.group(1) else "lander"


def commit_time(path):
    """The time of the last commit that changed the file, or None if git does not have the file as it is."""
    d = os.path.dirname(os.path.abspath(path))
    try:
        changed = subprocess.run(["git", "status", "--porcelain", "--", os.path.basename(path)], cwd=d,
                                 capture_output=True, text=True, timeout=20)
        if changed.returncode != 0 or changed.stdout.strip():
            return None
        out = subprocess.run(["git", "log", "-1", "--format=%ct", "--", os.path.basename(path)], cwd=d,
                             capture_output=True, text=True, timeout=20)
        if out.returncode != 0 or not out.stdout.strip():
            return None
        return float(out.stdout.strip())
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def run_time(path):
    t = commit_time(path)
    return os.path.getmtime(path) if t is None else t


def streams(directory, demo="any"):
    """The streams of that demo, newest first."""
    found = []
    for path in glob.glob(os.path.join(directory, "demo*.jsonl.gz")):
        d = demo_of(path)
        if d is None or (demo != "any" and d != demo):
            continue
        day = NAME.match(os.path.basename(path)).group(2)
        found.append((day, run_time(path), d == "lander", path))
    # newest day, then newest time, then the lander's before the pump's, then by name
    found.sort(key=lambda f: f[3])
    found.sort(key=lambda f: (f[0], f[1], f[2]), reverse=True)
    return [f[3] for f in found]


def newest(directory, demo="any", need_record=False):
    for path in streams(directory, demo):
        if not need_record or os.path.isfile(path[:-len(".jsonl.gz")] + ".txt"):
            return path
    return None


def main():
    args = sys.argv[1:]
    record = "--record" in args
    args = [a for a in args if a != "--record"]
    directory = os.path.join(ROOT, "reports")
    if "--dir" in args:
        i = args.index("--dir")
        directory = args[i + 1]
        del args[i:i + 2]
    demo = args[0] if args else "any"
    if demo not in ("any", "lander", "pump") or len(args) > 1:
        print(__doc__, file=sys.stderr)
        return 2
    path = newest(directory, demo, need_record=record)
    if path is None:
        return 1
    if record:
        path = path[:-len(".jsonl.gz")] + ".txt"
    print(os.path.relpath(path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
