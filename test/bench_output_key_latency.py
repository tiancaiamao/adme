#!/usr/bin/env python3
"""Repeatable S1 measurement: NORMAL-key latency behind a streaming `+output`.

Starts `adme` in its own isolated tmux socket, runs `seq 1 N` via `@`, focuses
the output window with `Space w j`, and measures until the title shows
`+output`. No user tmux session is touched.

    python3 test/bench_output_key_latency.py [N]   # default 60000
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
N = sys.argv[1] if len(sys.argv) > 1 else "60000"
SOCK = "adme-ux-bench-" + str(os.getpid())
SESSION = "ux-bench"
TMUX = ["tmux", "-L", SOCK]


def tmux(*args):
    return subprocess.run(TMUX + list(args), capture_output=True, text=True)


def title():
    out = tmux("capture-pane", "-p", "-t", SESSION).stdout.splitlines()
    return out[0] if out else ""


def main():
    with tempfile.TemporaryDirectory(prefix="adme-ux-bench-") as td:
        inp = pathlib.Path(td) / "stream.txt"
        inp.write_text("seq 1 %s\n" % N)
        tmux("kill-session", "-t", SESSION)
        tmux("new-session", "-d", "-s", SESSION, "-x", "100", "-y", "30",
             "cd %s && ./scripts/adme %s; echo EXITED=$?; exec sh" % (ROOT, inp))
        try:
            time.sleep(2)
            for key in ("V", "@"):
                tmux("send-keys", "-t", SESSION, key)
            time.sleep(0.3)
            t0 = time.monotonic()
            for key in ("Space", "w", "j", "w"):
                tmux("send-keys", "-t", SESSION, key)
            t1 = None
            for _ in range(200):
                if "+output" in title():
                    t1 = time.monotonic()
                    break
                time.sleep(0.05)
            if t1 is None:
                print("TIMEOUT 10000ms title=%r" % title())
                return 1
            print("N=%s key_latency_ms=%.0f" % (N, (t1 - t0) * 1000))
            return 0
        finally:
            tmux("send-keys", "-t", SESSION, "q")
            tmux("kill-session", "-t", SESSION)


if __name__ == "__main__":
    sys.exit(main())