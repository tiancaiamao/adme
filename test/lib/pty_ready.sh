#!/bin/sh
# test/lib/pty_ready.sh — 七个 pty 用例脚本共用的**真 pty 入口**（task B3）。
#
# 就绪握手**只实现一份**，在 test/lib/pty_drive.py（python3 + openpty，见其头注释
# 讲清了为什么不能用 `script(1)` 的日志轮询）。本文件只做两件事：定位它、检查依赖。
# 用法：`cd` 到仓库根后 `. test/lib/pty_ready.sh`，然后调用 `pty_drive ...`。
ADME_PTY_DRIVER=${ADME_PTY_DRIVER:-test/lib/pty_drive.py}
: "${TA_COMPILE_HEAP:=268435456}"
export TA_COMPILE_HEAP

# pty_available：0 = 可用；非 0 = 不可用（原因打到 stdout，供调用方写 SKIP 行）。
# 七个 pty 脚本一律在前置检查里用它：
#     if ! reason=$(pty_available); then echo "SKIP: $reason"; exit 77; fi
# 缺依赖必须在**入口**就判掉：否则 python3 的 `command not found` 会变成 shell 的
# 127，被 `pty_drive` 的调用方当成"握手/会话超时"，把真因埋到下一行去（B3-fix1 A）。
# 原因行要能直接照抄：写清缺什么、谁需要它、怎么补。
pty_available() {
  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 not found — the real-pty driver ($ADME_PTY_DRIVER) needs it; install python3 and re-run (macOS: 'brew install python3', Debian/Ubuntu: 'apt-get install python3')"
    return 1
  fi
  if [ ! -f "$ADME_PTY_DRIVER" ]; then
    echo "pty driver '$ADME_PTY_DRIVER' not found — run from the repository root, or set ADME_PTY_DRIVER to test/lib/pty_drive.py"
    return 1
  fi
  return 0
}

# pty_drive：驱动一个真 pty 会话（就绪握手 + 定序按键）。参数与退出码见 pty_drive.py。
# 注意：不用管道 —— 旧法 `{ sleep 4; printf ...; } | script -q LOG sh -c CMD` 被替换成
# 一条命令，按键由 --send 在**就绪之后**写，绝不会被行规程回显。
#
# T2-FIX2 §C：就绪判定的两个旋钮都有默认值，脚本一个字不用改 ——
#   ADME_PTY_RETRIES   就绪握手失败后的重试次数（默认 2）；每次重试打
#                      `pty_drive: RETRY n/m`，成功打 `pty_drive: READY attempt=N`。
#   ADME_PTY_STATS     设成文件路径时，上面两个标记同时追加进该文件（run_all.sh
#                      用它汇总「几个 session / 几个重试过 / 就绪耗时分布」）。
#   ADME_PTY_READY_MAX 就绪阶段总预算秒（默认 120，含重试；按 monotonic 计，
#                      宿主休眠不计入）。可测性：`ADME_PTY_RETRIES=0` 可关掉重试
#                      复现「一次就红」，`ADME_PTY_READY_MAX=1` 可复现假红。
pty_drive() {
  python3 "$ADME_PTY_DRIVER" "$@"
}