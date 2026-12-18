#!/bin/sh
# test/lib/tmo.sh — `TMO <秒> <命令...>`：带墙钟超时跑一条命令（B18）。
#
# 为什么单独一个文件：它和 pty/frames 都无关，只是「POSIX sh 没有 timeout(1)」的
# 三级回退 —— 有 GNU coreutils 的 `timeout` 用它；macOS 上装了 coreutils 用
# `gtimeout`；两样都没有时退到 perl 的 alarm+exec（perl 在所有目标机上都自带）。
# 两个用例（tty_m3_9p、tty_u_after_open）原先各抄了一份，函数体逐字相同。
#
# 用法（`cd` 到仓库根后 source；本文件不依赖调用方任何东西）：
#   . test/lib/tmo.sh
#   TMO 30 "$@" < /dev/null > out 2> err     # 超时后 timeout(1) 以 124 退出
#   printf ':q\n' | TMO 120 ./scripts/adme --virtual "$fixture"
# 注意：perl 回退路径超时后由 SIGALRM 杀掉自己（退出码非 0、不是 124），调用方对
# 两种超时都必须「只要不是 0 就算超时」—— 与改动前两份拷贝的语义完全一致。
TMO() {
    if command -v timeout >/dev/null 2>&1; then timeout "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"
    else perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' "$@"
    fi
}