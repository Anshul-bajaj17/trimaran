#!/usr/bin/env python3
"""make host-test: viewer/newest.py picks the newest stream by the time of the run (PLAN.md 6.11).

Builds a small git repository as a clone leaves one: two runs committed one after the other, every
file then written again in the order of the names, so that the file's own time says the older run is
the newer. That is the case in which make view-replay showed cc9a49c in place of 06cb7e1.
"""
import os
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "viewer"))
import newest  # noqa: E402

checks = 0
failed = 0


def check(what, ok, saw=""):
    global checks, failed
    checks += 1
    if not ok:
        failed += 1
        print("  FAIL: %s%s" % (what, " (saw %s)" % saw if saw != "" else ""))


def git(d, *args, when=None):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")
    if when is not None:
        env["GIT_AUTHOR_DATE"] = env["GIT_COMMITTER_DATE"] = "%d +0000" % when
    subprocess.run(["git", "-c", "commit.gpgsign=false"] + list(args), cwd=d, env=env, check=True,
                   capture_output=True)


def write(d, name, text="x\n", mtime=None):
    p = os.path.join(d, name)
    with open(p, "w") as f:
        f.write(text)
    if mtime is not None:
        os.utime(p, (mtime, mtime))
    return p


def base(p):
    return None if p is None else os.path.basename(p)


def main():
    t0 = 1795660000          # a moment on 26 November 2026
    with tempfile.TemporaryDirectory() as top:
        d = os.path.join(top, "reports")
        os.mkdir(d)
        git(top, "init", "-q")
        old = ["demo-20261126-cc9a49c", "demo-pump-20261126-cc9a49c"]
        new = ["demo-20261126-06cb7e1", "demo-pump-20261126-06cb7e1"]
        for n in old:
            write(d, n + ".jsonl.gz")
            write(d, n + ".txt")
        git(top, "add", "-A")
        git(top, "commit", "-q", "-m", "the first run", when=t0)
        for n in new:
            write(d, n + ".jsonl.gz")
            write(d, n + ".txt")
        git(top, "add", "-A")
        git(top, "commit", "-q", "-m", "the second run", when=t0 + 3600)
        # as a clone leaves them: written in the order of the names, moments apart
        for i, n in enumerate(sorted(os.listdir(d))):
            os.utime(os.path.join(d, n), (t0 + 9000 + i, t0 + 9000 + i))

        by_file_time = max((f for f in os.listdir(d) if f.endswith(".jsonl.gz")),
                           key=lambda f: os.path.getmtime(os.path.join(d, f)))
        check("the case is the one that went wrong: by the file's time alone the older run wins",
              "cc9a49c" in by_file_time, by_file_time)

        check("any: the lander stream of the later commit", base(newest.newest(d)) == new[0] + ".jsonl.gz",
              base(newest.newest(d)))
        check("pump: the pump stream of the later commit",
              base(newest.newest(d, "pump")) == new[1] + ".jsonl.gz", base(newest.newest(d, "pump")))
        check("lander: the lander stream of the later commit",
              base(newest.newest(d, "lander")) == new[0] + ".jsonl.gz", base(newest.newest(d, "lander")))
        order = [base(p) for p in newest.streams(d)]
        check("newest first, the lander's before the pump's of the same commit",
              order == [new[0] + ".jsonl.gz", new[1] + ".jsonl.gz", old[0] + ".jsonl.gz", old[1] + ".jsonl.gz"],
              order)

        # a run that is not committed counts by the time its file was written
        write(d, "demo-pump-20261126-live-wip.jsonl.gz", mtime=t0 + 7200)
        check("a stream that is not committed, written after the last commit, is the newest",
              base(newest.newest(d)) == "demo-pump-20261126-live-wip.jsonl.gz", base(newest.newest(d)))
        check("it has no record beside it: with a record asked for, the committed one",
              base(newest.newest(d, "pump", need_record=True)) == new[1] + ".jsonl.gz",
              base(newest.newest(d, "pump", need_record=True)))
        write(d, "demo-20261125-old-wip.jsonl.gz", mtime=time.time())
        check("the day in the name comes first: a stream of the day before is not the newest, whenever written",
              base(newest.newest(d, "lander")) == new[0] + ".jsonl.gz", base(newest.newest(d, "lander")))
        write(d, "notes.jsonl.gz", mtime=time.time())
        check("a file that is not a demo's stream is passed over",
              "notes.jsonl.gz" not in [base(p) for p in newest.streams(d)])

        # the command, as the Makefile and scripts/viewer_test.sh call it
        out = subprocess.run([sys.executable, os.path.join(ROOT, "viewer", "newest.py"), "lander", "--record",
                              "--dir", d], capture_output=True, text=True, cwd=top)
        check("newest.py lander --record prints the record of the later commit",
              out.returncode == 0 and out.stdout.strip().endswith(new[0] + ".txt"), out.stdout.strip())
        empty = os.path.join(top, "none")
        os.mkdir(empty)
        out = subprocess.run([sys.executable, os.path.join(ROOT, "viewer", "newest.py"), "--dir", empty],
                             capture_output=True, text=True)
        check("no stream: status 1 and nothing printed", out.returncode == 1 and out.stdout == "",
              "%d %r" % (out.returncode, out.stdout))

    print("test_newest: %d checks, %d failed" % (checks, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
