#!/usr/bin/env python3
"""M3-T5 A9 client: exercises the PRODUCTION socket conn_loop's framing.

The existing wire test feeds one frame at a time to fs9p.step(); it cannot see
the connection layer. This client sends three frames in one write, splits one
frame across two writes, and sends a frame larger than msize, then reports one
PASS/FAIL line per case. It is spawned by test/m3_a9_test.ta.
"""
import os
import socket
import struct
import sys
import time

SOCK, RESULT = sys.argv[1:3]
TIMEOUT = 4.0


def u32(n):
    return struct.pack("<I", n)


def pstr(b):
    if isinstance(b, str):
        b = b.encode()
    return struct.pack("<H", len(b)) + b


def frame(typ, tag, body=b""):
    return u32(7 + len(body)) + bytes([typ]) + struct.pack("<H", tag) + body


def recv_exact(s, n):
    out = b""
    while len(out) < n:
        b = s.recv(n - len(out))
        if not b:
            raise RuntimeError("EOF")
        out += b
    return out


def recv_frame(s):
    size, typ, tag = struct.unpack("<IBH", recv_exact(s, 7))
    if size < 7:
        raise RuntimeError("short size %d" % size)
    return typ, tag, recv_exact(s, size - 7)


def verdict(label, fn):
    try:
        return "%s=PASS %s" % (label, fn())
    except Exception as exc:
        return "%s=FAIL %s: %s" % (label, type(exc).__name__, exc)


def case_b(s):
    # One whole Tversion frame, split at an arbitrary byte boundary.
    f = frame(100, 1, u32(8192) + pstr("9P2000"))
    s.sendall(f[:3])
    time.sleep(0.3)
    s.sendall(f[3:])
    typ, tag, _ = recv_frame(s)
    if (typ, tag) != (101, 1):
        raise RuntimeError("type=%d tag=%d, want 101/1" % (typ, tag))
    return "tag=1 type=101"


def case_a(s):
    # Three separate Tattach frames in ONE write; all must be answered.
    fs = b"".join(frame(104, t, u32(t - 1) + u32(0xffffffff) + pstr("") + pstr(""))
                  for t in (2, 3, 4))
    s.sendall(fs)
    got = [recv_frame(s) for _ in range(3)]
    tags = [g[1] for g in got]
    types = [g[0] for g in got]
    if tags != [2, 3, 4] or types != [105, 105, 105]:
        raise RuntimeError("tags=%s types=%s, want 2,3,4 / 105,105,105" % (tags, types))
    return "tags=%s types=%s" % (",".join(map(str, tags)), ",".join(map(str, types)))


def case_c(s):
    # Frame_size > negotiated msize: the socket path must answer Rerror, not
    # silently drop the (possibly multi-read) bytes.
    big = frame(104, 5, u32(1) + u32(0xffffffff) + pstr(b"u" * 8300) + pstr(""))
    if len(big) <= 8192:
        raise RuntimeError("fixture too small: %d" % len(big))
    s.sendall(big)
    typ, tag, data = recv_frame(s)
    if typ != 107 or tag != 5:
        raise RuntimeError("type=%d tag=%d, want 107/5" % (typ, tag))
    n = struct.unpack("<H", data[:2])[0]
    msg = data[2:2 + n].decode(errors="replace")
    if msg != "9p: msize exceeded":
        raise RuntimeError("msg=%r" % msg)
    return "tag=5 type=107 msg=9p: msize exceeded"


def main():
    lines = []
    s = None
    try:
        deadline = time.monotonic() + 30
        while not os.path.exists(SOCK) and time.monotonic() < deadline:
            time.sleep(0.02)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(TIMEOUT)
        s.connect(SOCK)
        lines.append(verdict("B", lambda: case_b(s)))
        lines.append(verdict("A", lambda: case_a(s)))
        lines.append(verdict("C", lambda: case_c(s)))
    except Exception as exc:
        lines = ["B=FAIL setup %s: %s" % (type(exc).__name__, exc),
                 "A=FAIL setup %s: %s" % (type(exc).__name__, exc),
                 "C=FAIL setup %s: %s" % (type(exc).__name__, exc)]
    finally:
        if s is not None:
            s.close()
        # Atomic publish: the TA side waits for `result` and must never read
        # the empty file between open() and the first write().
        tmp = RESULT + ".tmp"
        with open(tmp, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, RESULT)


if __name__ == "__main__":
    main()