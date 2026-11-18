#!/usr/bin/env python3
"""M3-T5 external 9p client used by test/tty_m3_9p.sh.

Runs INSIDE the pty session (backgrounded by the shell) so its phase markers
are visible to pty_drive's --wait steps. It speaks the already-shipped 9P2000
subset over the AF_UNIX socket; no editor internals and no fixed-sleep sync.
"""
import os
import socket
import stat
import struct
import subprocess
import sys
import time
import traceback

BASE, SOCK, LOG = sys.argv[1:4]


def marker(name, value="1"):
    with open(os.path.join(BASE, name), "w") as f:
        f.write(value)


def say(tag):
    print(tag, flush=True)


def u32(n):
    return struct.pack("<I", n)


def u64(n):
    return struct.pack("<Q", n)


def pstr(s):
    b = s.encode() if isinstance(s, str) else s
    return struct.pack("<H", len(b)) + b


def frame(typ, tag, body=b""):
    return u32(7 + len(body)) + bytes([typ]) + struct.pack("<H", tag) + body


def recv_exact(sock, n):
    out = b""
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise RuntimeError("socket EOF while reading frame")
        out += chunk
    return out


def recv_frame(sock):
    size, typ, tag = struct.unpack("<IBH", recv_exact(sock, 7))
    return typ, tag, recv_exact(sock, size - 7)


def rpc(sock, typ, tag, body=b""):
    sock.sendall(frame(typ, tag, body))
    t, got_tag, data = recv_frame(sock)
    if got_tag != tag:
        raise RuntimeError("tag mismatch: %d != %d" % (got_tag, tag))
    if t == 107:
        n = struct.unpack("<H", data[:2])[0]
        raise RuntimeError("Rerror: " + data[2:2 + n].decode(errors="replace"))
    return t, data


def read_data(b):
    return b[4:4 + struct.unpack("<I", b[:4])[0]]


def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(15)
    s.connect(SOCK)
    return s


def walk_open(sock, fid, names, mode):
    ns = b"".join(pstr(x) for x in names)
    rpc(sock, 110, fid + 100, u32(1) + u32(fid) + struct.pack("<H", len(names)) + ns)
    rpc(sock, 112, fid + 110, u32(fid) + bytes([mode]))


def read_path(sock, fid, names, tag):
    walk_open(sock, fid, names, 0)
    _, b = rpc(sock, 116, tag, u32(fid) + u64(0) + u32(8192))
    rpc(sock, 120, tag + 1, u32(fid))
    return read_data(b)


def write_path(sock, fid, names, data, tag):
    walk_open(sock, fid, names, 1)
    rpc(sock, 118, tag, u32(fid) + u64(0) + u32(len(data)) + data)
    rpc(sock, 120, tag + 1, u32(fid))


def read_log(sock):
    return read_path(sock, 16, ["log"], 60).decode(errors="replace")


def wait_log(needle, timeout=15):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            with open(LOG, "rb") as f:
                if needle.encode() in f.read():
                    return True
        except OSError:
            pass
        time.sleep(0.05)
    raise RuntimeError("pty log never showed " + needle)


def main():
    end = time.monotonic() + 30
    while not os.path.exists(SOCK) and time.monotonic() < end:
        time.sleep(0.02)
    if not os.path.exists(SOCK):
        raise RuntimeError("socket never appeared: " + SOCK)
    smode = stat.S_IMODE(os.stat(SOCK).st_mode)
    dmode = stat.S_IMODE(os.stat(os.path.dirname(SOCK)).st_mode)
    if smode != 0o600 or dmode != 0o700:
        raise RuntimeError("bad socket/dir mode: %o/%o" % (smode, dmode))

    s = connect()
    rpc(s, 100, 1, u32(8192) + pstr("9P2000"))
    rpc(s, 104, 2, u32(1) + u32(0xffffffff) + pstr("") + pstr(""))
    idx = read_path(s, 10, ["index"], 20).decode()
    if "m3t5.txt" not in idx:
        raise RuntimeError("/index missing fixture: %r" % idx)

    # A6 @ needs a +output window to exist; the real exec run below creates
    # it AND fires the rule from ExecOut (no listener attached yet).
    wait_log("m3rule-hit")

    # Arm ONE suspended read before the pty sends jV@.
    walk_open(s, 15, ["0", "event"], 0)
    s.sendall(frame(116, 90, u32(15) + u64(0) + u32(8192)))
    # The fs actor serializes frames: this tag write's reply proves the parked
    # Tread above has already been processed and the watch count is 1.
    write_path(s, 17, ["0", "tag"], b"M3T5ARMED", 46)
    say("M3T5ARMED")

    t, tag, raw = recv_frame(s)
    if t != 117 or tag != 90:
        raise RuntimeError("bad event reply: type=%d tag=%d" % (t, tag))
    payload = read_data(raw).decode()
    header, data = payload.split("\n", 1)
    fields = header.split(" ")
    body = data[:-1]
    if fields[:3] != ["execute", "scratch", "0"] or fields[4] != str(len(body.encode())):
        raise RuntimeError("bad A6 header: %r" % header)
    if body != "echo M3RULE ping\n":
        raise RuntimeError("bad A6 body: %r" % body)
    full_body = "echo warm\necho M3RULE ping\n"
    if read_path(s, 11, ["0", "body"], 30).decode() != full_body:
        raise RuntimeError("editor took the built-in path while a read was parked")
    write_path(s, 12, ["0", "addr"], b"2,2", 40)
    write_path(s, 13, ["ctl"], b"dot=addr", 42)
    write_path(s, 14, ["0", "data"], b"echo M3RULE ping\n", 44)
    if read_path(s, 11, ["0", "body"], 32).decode() != full_body:
        raise RuntimeError("client write-back did not land")
    say("M3T5EVENT")

    # A3 + A7/L4 while the first client is live.
    second = connect()
    second.settimeout(5)
    if second.recv(16) != b"":
        raise RuntimeError("second client was not closed")
    second.close()
    if "9p: single client only" not in read_log(s):
        raise RuntimeError("single-client log line missing")
    # /index renders the window tag, which this client just renamed to
    # M3T5ARMED; /0/body is the stable proof that the live conn still serves.
    if read_path(s, 11, ["0", "body"], 22).decode() != full_body:
        raise RuntimeError("first client stopped serving after rejection")
    p = subprocess.run(["./scripts/adme", "--virtual", "-9p=" + SOCK],
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=20)
    err = p.stderr.decode(errors="replace")
    if p.returncode == 0 or SOCK not in err or not os.path.exists(SOCK):
        raise RuntimeError("live-occupancy refusal wrong: rc=%d err=%r" % (p.returncode, err))
    if read_path(s, 11, ["0", "body"], 24).decode() != full_body:
        raise RuntimeError("live server died after a refused second listen")
    say("M3T5NET")

    # Half-close and read to EOF: the server closes only AFTER the editor-mailbox
    # barrier completes, so this is an event-driven wait for watch cleanup.
    s.shutdown(socket.SHUT_WR)
    while s.recv(256):
        pass
    s.close()
    say("M3T5DISCONNECTED")
    marker("client.done")
    print("M3T5 CLIENT PASS", flush=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - markers carry the diagnosis
        marker("client.error", traceback.format_exc())
        marker("client.done")
        print("M3T5 CLIENT FAIL: %r" % (exc,), flush=True)
        raise SystemExit(1)