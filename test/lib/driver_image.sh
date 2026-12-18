#!/bin/sh
# test/lib/driver_image.sh — 测试专用 driver 的**编译产物缓存**（B16）。
#
# 为什么：tty 组有 9 个用例不起 app/main.tabc，而是起 test/m1_driver.ta 这种
# 「测试专用程序」(spec §2.6)。`tinyactor run x.ta` 是**现编现跑**（上游 CLI 的
# run_tavm），`tinyactor run x.tabc` 才是直接 `tavm -q`（run_image，零编译）。
# driver 把 app/main.ta 的编辑器装配全 import 进来 ⇒ 单次编译在 CI runner 上
# 实测 20-50s，而 tty_m2_t5.sh 一轮开 4 个 pty ⇒ 200s+ ⇒ 撞 run_all.sh 的 240s
# 外层硬超时（`TTY_HARD_TMO`）。这里把编译做成**每个源码状态只编一次**：一轮
# 整跑里每个 driver 编 1 次，此后每次 pty 启动都只是 exec 一个已有镜像。
#
# 用法（`cd` 到仓库根、TINYACTOR 已解析后；9 个 tty_*.sh 各调一次）：
#   . test/lib/driver_image.sh
#   drv_img=$(tty_driver_image test/m1_driver.ta) || exit 1
#   ... 之后 pty 里跑 `'$TINYACTOR' run '$drv_img'`（镜像路径，不是 .ta）。
#
# 判据（mtime）：镜像比**任何一个**可能进镜像的输入旧 ⇒ 重编。输入集 = 仓内
# app/lib/test 下所有 *.ta（含 driver 自己与它 import 的全部模块）+ tinyactor.lock
# + 工具链的 lib/*.ta 与 C 模块（*.dylib/*.so）+ tinyactor CLI 本身。
# 取「全仓 .ta」而不是只算 driver 的 import 闭包是**有意的保守**：闭包要解析
# import 图（还要跨 vendor 树与工具链树），算漏一个的后果是拿旧镜像跑新断言
# （假绿）；多编一次只花几秒，且只在源码真变了的时候发生（一轮整跑里 0 次）。
# 失效路径：`touch` 任何 app/lib/test 下的 .ta（或改 tinyactor.lock / 换工具链）
# ⇒ 该文件比镜像新 ⇒ 下次调用重编，stderr 打
# `tty_driver_image: compiling ...`（验收 2 看这行）。
#
# 并发：先编到同目录的临时名（含 $$），成功后 `mv` 覆盖 —— POSIX rename 是原子的，
# 读者要么看不到文件、要么看到完整镜像，绝不会读到半个 .tabc。再加一把
# mkdir 锁（原子的）让同一个 driver 同一时刻只编一份：拿不到锁的进程等镜像
# 变新鲜后直接用；等不到（锁超龄/编译失败）就自己编 —— 正确性由 rename 保证，
# 锁只省 CPU，不参与判定。（tty_m2_t5.sh 一轮起 4 个 pty，但镜像由脚本**在
# 起 pty 之前**编好，所以那一轮里根本不会并发编译。）
#
# 产物落在 .build/tty-drivers/（.build/ 已在 .gitignore）——**不入库**。
#
# 失败一律可读（绝不静默跳过）：缺 TINYACTOR / 源文件不存在 / 缓存目录不可写 /
# 编译失败 都打一行 "tty_driver_image: ..." 到 stderr 并返回非 0，调用方 `|| exit 1`
# 后 run_all.sh 记成 FAIL (exit 1) 并附上这行原因。

TTY_DRIVER_ROOT=$(pwd)
TTY_DRIVER_DIR=${ADME_TTY_DRIVER_DIR:-.build/tty-drivers}

# _tty_driver_fresh <image>：0 = 镜像比所有输入新（可直接跑）。
_tty_driver_fresh() {
    tdf_img=$1
    [ -f "$tdf_img" ] || return 1
    tdf_ta=$(CDPATH= cd -- "$(dirname -- "$TINYACTOR")" && pwd)
    tdf_newer=$(find "$TTY_DRIVER_ROOT/app" "$TTY_DRIVER_ROOT/lib" "$TTY_DRIVER_ROOT/test" \
        -name '*.ta' -newer "$tdf_img" -print 2>/dev/null | head -1)
    [ -z "$tdf_newer" ] || return 1
    for tdf_f in "$TTY_DRIVER_ROOT/tinyactor.lock" "$TINYACTOR"; do
        if [ -f "$tdf_f" ] && [ "$tdf_f" -nt "$tdf_img" ]; then return 1; fi
    done
    tdf_newer=$(find "$tdf_ta/lib" -type f \( -name '*.ta' -o -name '*.dylib' -o -name '*.so' \) \
        -newer "$tdf_img" -print 2>/dev/null | head -1)
    [ -z "$tdf_newer" ] || return 1
    return 0
}

# tty_driver_image <driver.ta>：必要时编译，成功后在 **stdout** 打镜像路径。
tty_driver_image() {
    tdi_src=${1:-}
    if [ -z "$tdi_src" ]; then
        echo "tty_driver_image: missing driver path (usage: tty_driver_image test/<driver>.ta)" >&2
        return 2
    fi
    if [ ! -f "$tdi_src" ]; then
        echo "tty_driver_image: driver source not found: $tdi_src (run from the repository root)" >&2
        return 2
    fi
    if [ -z "${TINYACTOR:-}" ] || [ ! -x "$TINYACTOR" ]; then
        echo "tty_driver_image: TINYACTOR is not an executable: '${TINYACTOR:-}' (resolve the toolchain before calling)" >&2
        return 2
    fi
    tdi_name=$(basename "$tdi_src" .ta)
    tdi_dir=$TTY_DRIVER_DIR
    tdi_img=$tdi_dir/$tdi_name.tabc
    if _tty_driver_fresh "$tdi_img"; then
        printf '%s\n' "$tdi_img"
        return 0
    fi
    if ! mkdir -p "$tdi_dir" 2>/dev/null || [ ! -w "$tdi_dir" ]; then
        echo "tty_driver_image: cache dir not writable: $tdi_dir (the driver image cannot be built; fix permissions or set ADME_TTY_DRIVER_DIR)" >&2
        return 1
    fi
    # 单飞锁：别的进程正在编同一个 driver 就等它 mv 出镜像（最多 60s）。
    tdi_lock=$tdi_dir/.$tdi_name.lock
    tdi_mine=0
    tdi_n=0
    while [ "$tdi_n" -lt 120 ]; do
        if mkdir "$tdi_lock" 2>/dev/null; then tdi_mine=1; break; fi
        _tty_driver_fresh "$tdi_img" && break
        sleep 0.5
        tdi_n=$((tdi_n + 1))
    done
    if [ "$tdi_mine" -eq 0 ] && _tty_driver_fresh "$tdi_img"; then
        printf '%s\n' "$tdi_img"
        return 0
    fi
    echo "tty_driver_image: compiling $tdi_src -> $tdi_img (stale or missing)" >&2
    tdi_tmp=$tdi_dir/.$tdi_name.$$.tabc
    if ! "$TINYACTOR" build "$TTY_DRIVER_ROOT/$tdi_src" "$TTY_DRIVER_ROOT/$tdi_tmp" 1>&2; then
        rm -f "$TTY_DRIVER_ROOT/$tdi_tmp"
        [ "$tdi_mine" -eq 1 ] && rmdir "$tdi_lock" 2>/dev/null
        echo "tty_driver_image: compile FAILED for $tdi_src (compiler output above)" >&2
        return 1
    fi
    if ! mv -f "$TTY_DRIVER_ROOT/$tdi_tmp" "$TTY_DRIVER_ROOT/$tdi_img"; then
        rm -f "$TTY_DRIVER_ROOT/$tdi_tmp"
        [ "$tdi_mine" -eq 1 ] && rmdir "$tdi_lock" 2>/dev/null
        echo "tty_driver_image: cannot install $tdi_img (mv failed)" >&2
        return 1
    fi
    [ "$tdi_mine" -eq 1 ] && rmdir "$tdi_lock" 2>/dev/null
    printf '%s\n' "$tdi_img"
    return 0
}