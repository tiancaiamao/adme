#!/usr/bin/env python3
# test/lib/pty_drive.py — 真 pty 会话驱动 + **就绪握手**（task B3；握手实现全仓唯一一份）
#
# 为什么需要它（B2 遗留 ②）：旧法 `{ sleep 4; printf '...'; } | script -q LOG
# sh -c CMD` 用**固定等待**猜应用已就绪。`scripts/adme` 冷启动（`make -B`，本机
# 实测 4.13-4.18s）比 sleep 长 ⇒ 键入落在应用进 raw mode **之前**，被 pty 行规程
# 回显 ⇒ transcript 不以 enter 序列开头 ⇒ **假 FAIL 且跳过该用例其余断言**
# （确定性复现：`touch app/view.ta && sh test/tty_tab_frame.sh` ⇒ rc=1）。
# 另外 BSD `script(1)` 的日志是块缓冲的（实测 2s 时 0 字节、进程退出才落盘），
# **没法**从外面轮询日志来判断就绪 —— 所以这里自己拿 pty master，一边读一边判定。
#
# 做法：openpty() + fork 出 `sh -c <--shell>`，父进程循环读 master（**读到就立刻
# 写入 --log**，不缓冲）。**就绪判据 = 输出里先后出现**
#     ESC[?1049h  （term.enter：alt-screen + raw mode 已建立）
#     ESC[?25h    （首帧末尾：每帧以 caret CUP 紧跟 ?25h 收尾）
# 两者都命中才认为「应用真的起来了」，**带上界超时**：--ready-timeout（默认 30s）
# 是**静默窗口**（只要还有字节进来就顺延），--ready-max（默认 120s）是整个就绪
# 阶段（含重试）的硬上限。
#
# T2-FIX2 §C（挂钟不稳）：所有截止时间都用 time.monotonic() 算。宿主休眠会让
# time.time() 跳变（实测：整跑报 `ready timeout after 30.0s` 而该 pty 日志 0
# 字节；另一次报 `HARD TIMEOUT after 986s` 而预算 240s），monotonic 不含休眠
# 时间 ⇒ 判定与休眠无关。就绪握手超时会**自动重试**（--retries /
# ADME_PTY_RETRIES，默认 2），重试一律打 `RETRY n/m`，成功一律打
# `READY attempt=N`（这两个标记同时写 stderr 与 ADME_PTY_STATS 指向的文件，
# 因为多数 pty 脚本会把 stderr 收进临时目录）⇒ 日志里看得出绿是第几次绿的。重试不改变退出码语义
# （超时还是 124，绝不把失败当成功）。
# 就绪后才按参数列表顺序执行步骤（顺序 = 命令行顺序，见下），所以按键不会再被回显。
#
# 用法（七个 pty 脚本共用；`test/lib/pty_ready.sh` 只做定位 + 依赖检查）：
#   pty_drive --log LOG --rows 24 --cols 80 --shell 'stty rows 24 cols 80; sh ./scripts/adme F; echo ADME-RC=$? > rc' \
#             --send 'i' --sleep 1 --send 'X' --sleep 1 --send '\e' --sleep 1 --send ':' --sleep 1 --send 'q!\n'
#
# 参数：
#   --log FILE            会话原始输出（= 终端实际收到的字节；**增量落盘**，非缓冲）
#   --shell CMD           pty 上跑 `sh -c CMD`（与旧 `script -q LOG sh -c CMD` 同义）
#   --rows N --cols N     窗口尺寸（在 fork **之前**设好，消除 TIOCGWINSZ 竞态）
#   --ready-timeout S     就绪**静默**窗口（默认 30；有字节进来就顺延）
#   --ready-max S         就绪阶段总预算（含重试，默认 120；按 monotonic 计）
#   --retries N           就绪握手失败后的重试次数（默认 2，env ADME_PTY_RETRIES）
#   --step-timeout S      `--wait` 单步超时（默认 20）
#   --session-timeout S   整个会话超时（默认 120；防「应用 wedge 住」把测试挂死）
#   --send STR            写入 pty（**一次 write = 一个编辑器批次**，与旧脚本的
#                         逐块 printf 同义）；STR 里支持 \n \r \t \e \\ \xHH 转义；
#                         空串忽略（调用方可以无条件传，如「无按键」用例）
#   --sleep S             等待 S 秒（用于保持「逐块按键」的节奏）
#   --wait STR            等到输出里出现 STR（**比 sleep 更确定的同步点**），超时即失败
#   --resize ROWS COLS     改 pty 的 winsize 给从端发 SIGWINCH（T5c 真 resize）
#
# 退出码：
#   子进程自己的退出码（`sh -c CMD` 的 rc；脚本另有用 ADME-RC 文件核对 editor 的 rc）
#   124 = 就绪握手 / --wait 步 / 会话超时（会话被 kill；stderr 给出可诊断信息）
#   125 = 子进程在**就绪之前**就退出了（构建/启动失败：stderr 给出子进程 rc）
#   126 = 本包装自身的用法错误（参数缺失等）
#
# 失败一律**响亮**：stderr 打 pty_drive 的 FAIL 行（就绪超时 / 子进程提前退出 /
# 会话 wedge），日志保持原样（不往里塞任何非 pty 字节 —— 逐字节断言靠它）。
# 绝不「超时就当 PASS」：调用方的 prefix/帧断言在缺字节时会照常 FAIL。
import errno
import fcntl
import os
import select
import signal
import struct
import sys
import termios
import time

# 就绪判据（有序）：enter 序列的头 + 首帧的尾。顺序敏感 —— 只等 ?25h 会
# 命中 leave 序列（?2004l ?25h ?1049l [0 q），那已经是应用要走的时候了。
ALT_ENTER = b"\x1b[?1049h"
FIRST_FRAME_TAIL = b"\x1b[?25h"
READY_PATTERNS = (ALT_ENTER, FIRST_FRAME_TAIL)

READ_SIZE = 65536
POLL_S = 0.05

USAGE = """usage: pty_drive.py --log FILE --shell CMD [--rows N] [--cols N]
                     [--ready-timeout S] [--ready-max S] [--retries N]
                     [--step-timeout S] [--session-timeout S]
                     [--send STR | --sleep S | --wait STR]...

真 pty 会话驱动 + 就绪握手（握手实现全仓唯一一份；README 见本文件头部注释）。
步骤按命令行顺序执行；退出码 0-123 = 子进程退出码, 124 = 超时, 125 = 就绪前子进程退出,
126 = 用法错误。失败信息一律写 stderr，pty 日志里只有会话原始字节。"""


def die(msg, code=126):
    sys.stderr.write("pty_drive: %s\n" % msg)
    sys.stderr.write(USAGE + "\n")
    sys.exit(code)


def unescape(s):
    """把 \\n \\r \\t \\e \\0 \\\\ \\xHH 解成字节（其余原样，含 UTF-8 直接量）。"""
    out = bytearray()
    i = 0
    simple = {"n": 0x0A, "r": 0x0D, "t": 0x09, "e": 0x1B, "a": 0x07,
              "b": 0x08, "0": 0x00, "\\": 0x5C}
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s):
            n = s[i + 1]
            if n in simple:
                out.append(simple[n])
                i += 2
                continue
            if n == "x" and i + 3 < len(s) + 1:
                try:
                    out.append(int(s[i + 2:i + 4], 16))
                    i += 4
                    continue
                except ValueError:
                    pass
        out.extend(c.encode("utf-8"))
        i += 1
    return bytes(out)


def parse_args(argv):
    opt = {"log": None, "shell": None, "rows": 24, "cols": 80,
           "ready_timeout": float(os.environ.get("ADME_PTY_READY_TIMEOUT", "60") or 60),
           "ready_max": float(os.environ.get("ADME_PTY_READY_MAX", "180") or 180),
           "step_timeout": 20.0,
           "session_timeout": 120.0,
           "retries": int(os.environ.get("ADME_PTY_RETRIES", "2") or 2)}
    steps = []
    floats = {"--ready-timeout": "ready_timeout", "--ready-max": "ready_max",
              "--step-timeout": "step_timeout", "--session-timeout": "session_timeout"}
    ints = {"--rows": "rows", "--cols": "cols", "--retries": "retries"}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            sys.stdout.write(USAGE + "\n")
            sys.exit(0)
        if i + 1 >= len(argv):
            die("missing value for %s" % a)
        v = argv[i + 1]
        if a == "--log":
            opt["log"] = v
        elif a == "--shell":
            opt["shell"] = v
        elif a in ints:
            try:
                opt[ints[a]] = int(v)
            except ValueError:
                die("bad integer for %s: %r" % (a, v))
        elif a in floats:
            try:
                opt[floats[a]] = float(v)
            except ValueError:
                die("bad number for %s: %r" % (a, v))
        elif a == "--send":
            # 空串忽略：调用方（如「本用例没有按键」）可以无条件传
            payload = unescape(v)
            if payload:
                steps.append(["send", payload, None])
        elif a == "--resize":
            # T5c: 一条步骤改两维；下面驱动里 ioctl + SIGWINCH，不引入新状态机。
            if i + 2 >= len(argv):
                die("missing cols for %s" % a)
            try:
                rr = int(v)
                cc = int(argv[i + 2])
            except ValueError:
                die("bad integers for %s: %r %r" % (a, v, argv[i + 2]))
            steps.append(["resize", (rr, cc), None])
            i += 1
        elif a == "--sleep":
            try:
                steps.append(["sleep", float(v), None])
            except ValueError:
                die("bad seconds for --sleep: %r" % v)
        elif a == "--wait":
            steps.append(["wait", unescape(v), None])
        else:
            die("unknown argument: %s" % a)
        i += 2
    if not opt["log"]:
        die("--log is required")
    if not opt["shell"]:
        die("--shell is required")
    if opt["rows"] < 1 or opt["cols"] < 1:
        die("--rows/--cols must be >= 1")
    return opt, steps


def set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class Session(object):
    def __init__(self, opt):
        self.opt = opt
        self.out = bytearray()       # 会话全部输出（--wait / 就绪判定都查它）
        self.log = open(opt["log"], "wb", buffering=0)
        self.ready_seen = 0          # 已按序命中的 READY_PATTERNS 个数
        self.eof = False
        self.child_rc = None
        self.t0 = time.monotonic()
        self.mfd = None
        self.sfd = None
        self.pid = None

    # ---- 会话生命周期 -----------------------------------------------------
    def spawn(self):
        self.mfd, self.sfd = os.openpty()
        set_winsize(self.sfd, self.opt["rows"], self.opt["cols"])   # fork 前设好
        self.pid = os.fork()
        if self.pid == 0:                     # ---- 子进程：pty 成为控制终端 ----
            try:
                os.close(self.mfd)
                os.setsid()
                fcntl.ioctl(self.sfd, termios.TIOCSCTTY, 0)
                os.dup2(self.sfd, 0)
                os.dup2(self.sfd, 1)
                os.dup2(self.sfd, 2)
                if self.sfd > 2:
                    os.close(self.sfd)
                os.execvp("sh", ["sh", "-c", self.opt["shell"]])
            except BaseException:
                os._exit(127)

    def kill(self):
        """SIGTERM 整个会话（子进程是 setsid 的组长），再 SIGKILL 兜底。"""
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(os.getpgid(self.pid), sig)
            except OSError:
                pass
            t = time.monotonic()
            while time.monotonic() - t < 0.5:
                p, st = os.waitpid(self.pid, os.WNOHANG)
                if p:
                    self.child_rc = st
                    return
                time.sleep(0.02)

    def reap(self, block=True):
        if self.child_rc is not None:
            return
        flags = 0 if block else os.WNOHANG
        try:
            p, st = os.waitpid(self.pid, flags)
        except OSError:
            return
        if p:
            self.child_rc = st

    def reap_bounded(self, secs=5.0):
        """Non-blocking reap loop, hard-capped (M1-T5b OPEN-GAP fix).

        The old timeout paths called the BLOCKING reap(): a child stuck in
        the uninterruptible 'E' state (observed in eval-m1-t3 §11: the pty
        shell wedged exiting while adme held the tty) never returns from
        waitpid, so the process hung AFTER its own --wait deadline had
        fired — the 124 was never delivered and the driver leaked. Every
        reap after a kill goes through here: give the child a bounded
        grace window, then report and move on (the kernel reaps the zombie
        when it finally unwedges; we never wait for that)."""
        t = time.monotonic()
        while time.monotonic() - t < secs:
            self.reap(block=False)
            if self.child_rc is not None:
                return True
            time.sleep(0.05)
        return False

    def exit_code(self):
        st = self.child_rc
        if st is None:
            return 126
        if os.WIFEXITED(st):
            return os.WEXITSTATUS(st)
        if os.WIFSIGNALED(st):
            return 128 + os.WTERMSIG(st)
        return 126

    # ---- 读 + 判定 --------------------------------------------------------
    def pump(self):
        """读一次 master（若可读）。返回是否读到**新字节**。"""
        r, _, _ = select.select([self.mfd], [], [], POLL_S)
        if not r:
            return False
        try:
            chunk = os.read(self.mfd, READ_SIZE)
        except OSError as e:
            if e.errno in (errno.EIO, errno.EBADF):     # 从端全关 = EOF
                self.eof = True
                return False
            raise
        if not chunk:
            self.eof = True
            return False
        self.out.extend(chunk)
        self.log.write(chunk)          # 增量落盘：被 kill 也留着已到手的字节
        return True

    def scan_ready(self):
        pos = 0
        seen = 0
        for pat in READY_PATTERNS:
            j = self.out.find(pat, pos)
            if j < 0:
                break
            pos = j + len(pat)
            seen += 1
        self.ready_seen = seen
        return seen == len(READY_PATTERNS)

    def diag(self, msg):
        sys.stderr.write("pty_drive: FAIL: %s\n" % msg)
        sys.stderr.write("pty_drive:   log=%s (%d bytes) shell=%r\n"
                         % (self.opt["log"], len(self.out), self.opt["shell"]))
        tail = bytes(self.out[-160:])
        sys.stderr.write("pty_drive:   tail=%r\n" % tail)


STATS = os.environ.get("ADME_PTY_STATS")


def note(msg):
    """就绪/重试的可观测性出口：stderr（人看）+ ADME_PTY_STATS 文件（run_all 汇总）。

    分成两个出口是因为多数 pty 脚本把 pty_drive 的 stderr 收进自己的临时目录
    （失败时才打印），只靠 stderr 的话整跑日志里就看不见「绿是第几次绿的」。"""
    line = "pty_drive: " + msg + "\n"
    sys.stderr.write(line)
    if STATS:
        try:
            with open(STATS, "a") as f:
                f.write(msg + "\n")
        except OSError:
            pass


def ready_note(attempt, opt, info):
    note("READY attempt=%d/%d t=%.2fs (%d bytes) log=%s"
         % (attempt, opt["retries"] + 1, info["t_ready"], info["out"], opt["log"]))


def drive(opt, steps, attempt, budget_end):
    """一次会话：spawn -> 就绪握手 -> 步骤 -> 收尾。

    返回 (rc, info)：rc 语义与原来的 main 一致（0-123 = 子进程退出码，
    124 = 超时，125 = 子进程在就绪之前退出，126 = 用法错误）；
    info = {"ready": bool, "t_ready": 秒, "out": pty 字节数}。

    FIX-C 的两点：截止时间全是 time.monotonic()；就绪窗口是**静默**窗口 ——
    只要还有字节进来就顺延（受 budget_end 与 --ready-max 的绝对上限约束），
    免得冷构建/高负载把「还在启动」误判成「起不来」。"""
    s = Session(opt)
    s.spawn()
    ready_quiet = s.t0 + opt["ready_timeout"]
    ready_hard = min(s.t0 + opt["ready_max"], budget_end)
    session_deadline = s.t0 + opt["session_timeout"]
    ready = False
    cur = None                      # 当前步骤（[kind, payload, deadline]）
    info = {"ready": False, "t_ready": 0.0, "out": 0}
    try:
        while True:
            got = s.pump()
            now = time.monotonic()

            if not ready:
                if got:
                    # 还有字节进来 = 构建/启动在动：静默窗口顺延（不许越过硬上限）
                    ready_quiet = min(now + opt["ready_timeout"], ready_hard)
                if s.scan_ready():
                    ready = True
                    info["ready"] = True
                    info["t_ready"] = now - s.t0
                    info["out"] = len(s.out)
                    ready_note(attempt, opt, info)
                    cur = None
                else:
                    s.reap(block=False)
                    if s.child_rc is not None and s.eof:
                        s.diag("child exited (rc=%d) BEFORE the app reached "
                               "alt-screen + first frame — build/startup failure?"
                               % s.exit_code())
                        info["out"] = len(s.out)
                        return 125, info
                    if now >= ready_quiet or now >= ready_hard:
                        s.kill()
                        if not s.reap_bounded():
                            s.diag("child survived SIGKILL (uninterruptible); "
                                   "not waiting for it")
                        info["out"] = len(s.out)
                        s.diag("ready timeout after %.1fs (silent window %.1fs, "
                               "hard cap %.1fs, %d bytes of output): no %s + %s in "
                               "the pty output — the app never entered "
                               "alt-screen/raw mode (keys would be echoed); raise "
                               "--ready-timeout/--ready-max for a slow cold build"
                               % (now - s.t0, opt["ready_timeout"],
                                  opt["ready_max"], len(s.out),
                                  ALT_ENTER.decode("latin-1").encode("unicode_escape").decode(),
                                  FIRST_FRAME_TAIL.decode("latin-1").encode("unicode_escape").decode()))
                        return 124, info
                    continue

            # ---- 就绪：按顺序跑步骤 ----
            if steps:
                if cur is not steps[0]:
                    cur = steps[0]
                    if cur[0] == "wait":
                        cur[2] = now + opt["step_timeout"]
                    elif cur[0] == "sleep":
                        cur[2] = now + cur[1]
                if cur[0] == "send":
                    os.write(s.mfd, cur[1])
                    steps.pop(0)
                    continue
                if cur[0] == "resize":
                    rr, cc = cur[1]
                    set_winsize(s.sfd, rr, cc)
                    try:
                        os.killpg(os.getpgid(s.pid), signal.SIGWINCH)
                    except OSError:
                        pass
                    steps.pop(0)
                    continue
                if cur[0] == "sleep":
                    if now >= cur[2]:
                        steps.pop(0)
                    continue
                if cur[0] == "wait":
                    if s.out.find(cur[1]) >= 0:
                        steps.pop(0)
                    elif now >= cur[2]:
                        s.kill()
                        if not s.reap_bounded():
                            s.diag("child survived SIGKILL (uninterruptible); "
                                   "not waiting for it")
                        s.diag("--wait timeout after %.1fs for %r (never appeared "
                               "in the pty output)" % (opt["step_timeout"], cur[1]))
                        return 124, info
                    continue

            # ---- 步骤跑完：等子进程收尾 ----
            s.reap(block=False)
            if s.child_rc is not None and s.eof:
                break
            if steps and s.eof:
                sys.stderr.write("pty_drive: session hit EOF with %d step(s) unsent "
                                 "(child rc=%s)\n" % (len(steps), s.exit_code()))
                break
            if now >= session_deadline:
                s.kill()
                if not s.reap_bounded():
                    s.diag("child survived SIGKILL (uninterruptible); "
                           "not waiting for it")
                s.diag("session timeout after %.1fs: child still running"
                       % opt["session_timeout"])
                return 124, info
    finally:
        try:
            s.log.close()
        except OSError:
            pass

    # bounded reap: the child already exited its loop; if it is wedged in a
    # state waitpid can't cut through (eval-m1-t3 §11), report 124 instead of
    # hanging the whole tty group on the final wait (the OPEN-GAP fix).
    if not s.reap_bounded():
        s.diag("child did not exit after SIGKILL (stuck uninterruptible); "
               "giving up without reaping — the zombie goes to init")
        return 124, info
    return s.exit_code(), info


def main(argv):
    opt, steps = parse_args(argv)
    attempts = opt["retries"] + 1
    budget_end = time.monotonic() + opt["ready_max"]
    last = 126
    for n in range(1, attempts + 1):
        # steps 会被 drive 就地消费，每次尝试给一份新的
        rc, info = drive(opt, [list(st) for st in steps], n, budget_end)
        if info["ready"]:
            return rc
        if rc != 124:
            return rc                  # 125/126/子进程 rc：不是就绪层的锅，不重试
        last = rc
        left = budget_end - time.monotonic()
        if n < attempts and left > 0:
            keep = "%s.try%d" % (opt["log"], n)
            try:
                os.replace(opt["log"], keep)
            except OSError:
                keep = "<unavailable>"
            note("RETRY %d/%d after %.2fs: no ready handshake (%d bytes of output, "
                 "%.0fs of ready budget left); previous attempt's log -> %s"
                 % (n, opt["retries"], info["t_ready"], info["out"], left, keep))
            continue
        note("GAVE UP after %d attempt(s), %d bytes of output (see the FAIL line "
             "above)" % (n, info["out"]))
        return last
    return last


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)