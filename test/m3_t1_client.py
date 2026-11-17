#!/usr/bin/env python3
"""M3-T1 external observer/client for test/m3_t1_test.ta.

Drives the AF_UNIX listener from OUTSIDE the VM: creates a stale socket,
observes the 0600 mode / inode replacement, measures non-blocking progress
via the tick file, does two byte-exact echo round trips, proves a live port is
not unlinked by a second listen(), and verifies cleanup.  All readiness is
handshaked through marker files; no fixed sleep is used for readiness.
"""
import os
import socket
import stat
import sys
import time

BASE = sys.argv[1]
SOCK = os.path.join(BASE, "s.sock")
DIR_READY = os.path.join(BASE, "dir.ready")
STALE_READY = os.path.join(BASE, "stale.ready")
STALE_INODE = os.path.join(BASE, "stale.inode")
READY = os.path.join(BASE, "ready")
ACCEPT_PARKED = os.path.join(BASE, "accept.parked")
TICKS = os.path.join(BASE, "ticks")
ECHO_ACK = os.path.join(BASE, "echo.ack")
BUSY_ACK = os.path.join(BASE, "busy.ack")
PROBE_DONE = os.path.join(BASE, "probe.done")
ECHO2_ACK = os.path.join(BASE, "echo2.ack")
CLEANED = os.path.join(BASE, "cleaned")
PY_DONE = os.path.join(BASE, "py.done")
PY_ERROR = os.path.join(BASE, "py.error")

PAYLOAD = b"PING-123\n"           # 9 bytes
REPLY = b"ACK:" + PAYLOAD         # 13 bytes
PARKED_TICKS = 10

FIELDS = {
    "connect": "0",
    "send_len": "0",
    "recv_len": "0",
    "echo_exact": "0",
    "ticks_parked": "0",
    "ticks_io": "0",
    "stale_inode_changed": "0",
    "socket_mode": "---",
    "busy_old_alive": "0",
    "cleanup_ok": "0",
    "python_ok": "0",
}


def emit(key, value):
    FIELDS[key] = str(value)
    with open(os.path.join(BASE, key), "w") as f:
        f.write(str(value))


def read_text(path, default=""):
    try:
        with open(path, "r") as f:
            return f.read()
    except OSError:
        return default


def wait_marker(path, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.02)
    return False


def ticks():
    try:
        return int(read_text(TICKS, "-1"))
    except ValueError:
        return -1


def wait_ticks(from_value, delta, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if ticks() - from_value >= delta:
            return True
        time.sleep(0.02)
    return False


def inode_of(path):
    return os.stat(path).st_ino


def mode_of(path):
    return format(stat.S_IMODE(os.stat(path).st_mode), "03o")


def roundtrip(ack_path):
    """Return (bytes_received, ack_seen)."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    try:
        s.connect(SOCK)
        s.sendall(PAYLOAD)
        got = b""
        end = time.monotonic() + 10
        while len(got) < len(REPLY) and time.monotonic() < end:
            chunk = s.recv(256)
            if not chunk:
                break
            got += chunk
    finally:
        s.close()
    return got, wait_marker(ack_path, 10)


def fail(msg):
    with open(PY_ERROR, "w") as f:
        f.write(msg)
    for k, v in FIELDS.items():
        emit(k, v)
    with open(PY_DONE, "w") as f:
        f.write("1")
    print("M3T1 CLIENT FAIL: " + msg)
    raise SystemExit(1)


def main():
    os.makedirs(BASE, mode=0o700, exist_ok=True)
    os.chmod(BASE, 0o700)
    with open(DIR_READY, "w") as f:
        f.write("1")

    # 1) stale socket: bound but abandoned (no unlink) -> ECONNREFUSED on probe.
    stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        stale.bind(SOCK)
    except OSError as e:
        fail("stale bind failed: %r" % (e,))
    old_ino = inode_of(SOCK)
    with open(STALE_INODE, "w") as f:
        f.write(str(old_ino))
    with open(STALE_READY, "w") as f:
        f.write("1")
    stale.close()  # file intentionally remains

    if not wait_marker(READY, 20):
        fail("TA listener never wrote READY")
    emit("socket_mode", mode_of(SOCK))
    emit("stale_inode_changed", int(inode_of(SOCK) != old_ino))

    if not wait_marker(ACCEPT_PARKED, 10):
        fail("server actor never signalled accept park")
    t_ready = ticks()
    if not wait_ticks(t_ready, PARKED_TICKS, 10):
        fail("tick loop stopped while accept was parked: from=%d now=%d" % (t_ready, ticks()))
    t0 = ticks()
    emit("ticks_parked", t0 - t_ready)

    # 2) byte-exact round trip #1.
    got1, ack1 = roundtrip(ECHO_ACK)
    if not ack1:
        fail("no ECHO_ACK from server")
    emit("connect", 1)
    emit("send_len", len(PAYLOAD))
    emit("recv_len", len(got1))
    emit("echo_exact", int(got1 == REPLY))
    # Give the 20ms tick actor a bounded chance to advance after the I/O;
    # a blocked VM would never advance it, so this stays a real assertion.
    wait_ticks(t0, 1, 5)
    emit("ticks_io", ticks() - t0)

    # 3) live-occupancy rejection must leave the first server usable.
    if not wait_marker(BUSY_ACK, 10):
        fail("no BUSY_ACK after second listen()")
    if not wait_marker(PROBE_DONE, 10):
        fail("server never drained the live-probe connection")
    got2, ack2 = roundtrip(ECHO2_ACK)
    if not ack2:
        fail("no ECHO2_ACK from server")
    emit("busy_old_alive", int(got2 == REPLY))

    # 4) cleanup by TA.
    if not wait_marker(CLEANED, 10):
        fail("no CLEANED marker")
    emit("cleanup_ok", int(not os.path.exists(SOCK)))

    ok = all([
        FIELDS["connect"] == "1",
        FIELDS["send_len"] == str(len(PAYLOAD)),
        FIELDS["recv_len"] == str(len(REPLY)),
        FIELDS["echo_exact"] == "1",
        int(FIELDS["ticks_parked"]) >= PARKED_TICKS,
        int(FIELDS["ticks_io"]) >= 1,
        FIELDS["stale_inode_changed"] == "1",
        FIELDS["socket_mode"] == "600",
        FIELDS["busy_old_alive"] == "1",
        FIELDS["cleanup_ok"] == "1",
    ])
    emit("python_ok", int(ok))
    with open(PY_DONE, "w") as f:
        f.write("1")
    print("M3T1 CLIENT " + ("PASS" if ok else "FAIL") + " " +
          " ".join("%s=%s" % (k, v) for k, v in sorted(FIELDS.items())))
    raise SystemExit(0 if ok else 1)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:  # noqa: BLE001 - report through the marker files
        fail("unexpected: %r" % (exc,))