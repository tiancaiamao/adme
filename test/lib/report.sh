#!/bin/sh
# test/lib/report.sh — 38 个 shell 用例共用的 PASS/FAIL 行输出与失败累计（B18）。
#
# 为什么：`say`/`ok`/`bad`/`check` 在 38 个脚本里各抄了一份（say 30、bad 26、ok 23、
# check 8）。同一名字在不同文件里还有两种写法：
#   ok()  { say "PASS $*"; }           vs  ok()  { printf 'PASS %s\n' "$*"; }
#   bad() { say "FAIL $*"; fail=1; }   vs  bad() { printf 'FAIL %s\n' "$*"; fail=1; }
# 而 `say` 本身就是 `printf '%s\n' "$*"`：两写法打印的字节完全相同（`$*` 在两处
# 都是「按 IFS 首字符连接后的同一个串」），`bad` 都置 fail=1。合并成语义自包含的
# 一份因此**不改变任何一行输出、不改变 fail 的累计口径**。
#
# 约定（source 后即可用，本文件**不依赖调用方先定义任何东西**）：
#   . test/lib/report.sh      # 在 `cd` 到仓库根之后（与 pty_ready.sh 同款）
#   fail=0                    # 计数仍由调用方自己初始化（与改动前逐字相同）
#   ok "label"                # -> "PASS label"
#   bad "label"               # -> "FAIL label"，并置 fail=1
#   check $? "label"          # $1 == 0 走 ok，否则走 bad（pty 会话就绪行）
#   say "..."                 # 普通行输出（段标题等）
# 收尾仍是调用方自己的
#   if [ "$fail" -eq 0 ]; then echo 'PASS <case>'; else echo "FAIL <case> ($fail checks)"; fi
# 注意：不用 `local`/`return 1` 之类的 bash 扩展 —— 这些脚本被 `sh`（POSIX）跑。
say() { printf '%s\n' "$*"; }
ok() { printf 'PASS %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
check() { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }
