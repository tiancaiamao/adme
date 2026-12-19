#!/usr/bin/env python3
"""M3-T5 external 9p client used by test/tty_m3_9p.sh.

Runs INSIDE the pty session (backgrounded by the shell) so its phase markers
are visible to pty_drive's --wait steps. It speaks the already-shipped 9P2000
subset over the AF_UNIX socket; no editor internals and no fixed-sleep sync.
"""
import errno
import os
import select
import socket
import stat
import struct
import subprocess
import sys
import time
import traceback

BASE, SOCK, LOG, FIXTURE2 = sys.argv[1:5]



def marker(name, value="1"):
    with open(os.path.join(BASE, name), "w") as f:
        f.write(value)


def say(tag):
    # The editor puts the shared pty in raw/nonblocking mode before the client
    # starts, so print(flush=True) can raise EAGAIN when the pty buffer is
    # briefly full under suite load. Wait for writability instead of sleeping.
    data = (tag + "\n").encode()
    fd = sys.stdout.fileno()
    while data:
        try:
            data = data[os.write(fd, data):]
        except OSError as exc:
            if exc.errno not in (errno.EAGAIN, errno.EWOULDBLOCK):
                raise
            if not select.select([], [fd], [], 10.0)[1]:
                raise TimeoutError("pty stdout not writable for phase marker " + tag)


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


def handshake(s):
    rpc(s, 100, 1, u32(8192) + pstr("9P2000"))
    rpc(s, 104, 2, u32(1) + u32(0xffffffff) + pstr("") + pstr(""))


def cli(*args, env=None):
    return subprocess.run(["./scripts/adme"] + list(args),
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=30, env=env)


def index_rows(text):
    rows = []
    for line in text.splitlines():
        parts = line.split(" ")
        if len(parts) >= 4:
            rows.append((parts[0], parts[1], parts[2], parts[3]))
    return rows


def focus_wid(text):
    for line in text.splitlines():
        if line.startswith("focus "):
            return line.split(" ")[1]
    raise RuntimeError("no focus line in /ctl: %r" % text)


def event_reply(sock, tag):
    t, got, raw = recv_frame(sock)
    if t != 117 or got != tag:
        raise RuntimeError("bad event reply: type=%d tag=%d want=%d" % (t, got, tag))
    return read_data(raw).decode()


def fixture_text(path):
    with open(path, "rb") as f:
        return f.read()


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
    # A cold `scripts/adme` rebuild can take >30s before bind(2); wait for the
    # editor's own ready marker rather than racing the build with a short cap.
    end = time.monotonic() + 120
    while not os.path.exists(SOCK) and time.monotonic() < end:
        time.sleep(0.02)
    if not os.path.exists(SOCK):
        raise RuntimeError("socket never appeared: " + SOCK)
    # The listener installs the socket with bind(2) and only then chmods it
    # 0600 (src/unixsock.c), so a path that exists can still be mid-install.
    # Sample the mode until it settles instead of asserting on that window.
    smode = dmode = 0
    end = time.monotonic() + 5.0
    while True:
        try:
            smode = stat.S_IMODE(os.stat(SOCK).st_mode)
            dmode = stat.S_IMODE(os.stat(os.path.dirname(SOCK)).st_mode)
        except OSError:
            smode = dmode = 0
        if (smode == 0o600 and dmode == 0o700) or time.monotonic() >= end:
            break
        time.sleep(0.02)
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

    # B3-1: multiple live connections. A second client gets its own fid table
    # and can write ctl; the first connection keeps serving throughout.
    # /index renders the tag renamed by the arming step, so /ctl is the stable
    # proof that a second live connection is served.
    second = connect()
    handshake(second)
    if "focus " not in read_path(second, 20, ["ctl"], 70).decode():
        raise RuntimeError("second client cannot read /ctl")
    write_path(second, 21, ["ctl"], b"echo M3T5MULTI", 71)
    if read_path(s, 11, ["0", "body"], 72).decode() != full_body:
        raise RuntimeError("first client stopped serving after second connected")
    say("M3T5MULTI")

    # Sequential short-lived clients are all served (no single-client gate).
    for i in range(3):
        c = connect()
        handshake(c)
        if "focus " not in read_path(c, 10, ["ctl"], 80 + i).decode():
            raise RuntimeError("short-lived client %d was refused" % i)
        c.close()
    log = read_log(s)
    if "9p: single client only" in log or log.count("9p: client connected") < 5:
        raise RuntimeError("shared log missing multi-client traces: %r" % log)

    # CLI: explicit socket wins; bare -9p must not eat the read/write verb.
    env_no = os.environ.copy()
    env_no.pop("ADME_9P_PATH", None)
    p = cli("-9p=", "read", "/ctl", env=env_no)
    if p.returncode != 1 or p.stderr.decode(errors="replace").strip() != \
            "adme: 9p: no socket (set ADME_9P_PATH or pass -9p=<path>)":
        raise RuntimeError("no-socket CLI error wrong: rc=%d err=%r" %
                           (p.returncode, p.stderr))
    p = cli("-9p=" + SOCK, "read", "/ctl")
    if p.returncode != 0 or b"focus " not in p.stdout:
        raise RuntimeError("cli read /ctl failed: rc=%d out=%r err=%r" %
                           (p.returncode, p.stdout, p.stderr))
    p = cli("-9p=" + SOCK, "write", "ctl", "echo M3T5CLI")
    if p.returncode != 0:
        raise RuntimeError("cli echo failed: rc=%d err=%r" % (p.returncode, p.stderr))
    wait_log("M3T5CLI")
    say("M3T5CLI")

    # External shell opens a fixture via ctl: real editor window, no `:` parser.
    fx = fixture_text(FIXTURE2)
    p = cli("-9p=" + SOCK, "write", "ctl", "open " + FIXTURE2)
    if p.returncode != 0:
        raise RuntimeError("cli open failed: rc=%d err=%r" % (p.returncode, p.stderr))
    idx = read_path(s, 10, ["index"], 90).decode()
    rows = index_rows(idx)
    opened = [r for r in rows if r[1] == FIXTURE2]
    if len(opened) != 1:
        raise RuntimeError("open did not create one window: %r" % idx)
    wid = focus_wid(read_path(s, 10, ["ctl"], 91).decode())
    if wid != opened[0][0]:
        raise RuntimeError("open did not focus the new window: %r %r" % (wid, idx))
    if read_path(s, 22, [wid, "body"], 92) != fx:
        raise RuntimeError("open body mismatch: %r" % read_path(s, 22, [wid, "body"], 92))
    p = cli("-9p=" + SOCK, "write", "ctl", "open " + FIXTURE2)
    if p.returncode != 0:
        raise RuntimeError("second cli open failed: rc=%d err=%r" % (p.returncode, p.stderr))
    idx2 = read_path(s, 10, ["index"], 93).decode()
    if len(index_rows(idx2)) != len(rows) or focus_wid(read_path(s, 10, ["ctl"], 94).decode()) != wid:
        raise RuntimeError("re-open created a duplicate window: %r" % idx2)
    p = cli("-9p=" + SOCK, "write", "ctl", "open " + FIXTURE2 + ".missing")
    if p.returncode == 0 or b"cannot open" not in p.stderr:
        raise RuntimeError("missing file open should fail: rc=%d err=%r" %
                           (p.returncode, p.stderr))

    # xdata = dot selection, independent of the addr register. Arm an event
    # read first: the pty's ggVj@ is the barrier that proves the selection is
    # in place before the byte-for-byte read below.
    walk_open(s, 30, [wid, "event"], 0)
    s.sendall(frame(116, 95, u32(30) + u64(0) + u32(8192)))
    # This ctl write doubles as the editor-mailbox barrier and as proof that
    # xdata must ignore addr (the selection spans two lines).
    write_path(s, 31, ["ctl"], b"addr=1,1", 96)
    say("M3T5XDATAARMED")
    payload = event_reply(s, 95)
    if not payload.startswith("execute "):
        raise RuntimeError("xdata event payload wrong: %r" % payload)
    wanted = b"alpha\nbeta\n"
    got = read_path(s, 32, [wid, "xdata"], 97)
    if got != wanted:
        raise RuntimeError("xdata mismatch: %r != %r" % (got, wanted))
    adata = read_path(s, 33, [wid, "data"], 98)
    if adata != b"alpha\n":
        raise RuntimeError("addr write-back did not land: " + repr(adata))
    say("M3T5XDATADONE")

    # A second server launch at the same socket is still refused by bind(2).
    p = subprocess.run(["./scripts/adme", "--virtual", "-9p=" + SOCK],
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=20)
    err = p.stderr.decode(errors="replace")
    if p.returncode == 0 or SOCK not in err or not os.path.exists(SOCK):
        raise RuntimeError("live-occupancy refusal wrong: rc=%d err=%r" % (p.returncode, err))
    if read_path(s, 11, ["0", "body"], 99).decode() != full_body:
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