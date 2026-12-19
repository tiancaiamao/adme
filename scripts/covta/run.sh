#!/bin/sh
# scripts/covta/run.sh — `make coverage-ta` 的全部逻辑：用 locked 工具链自己的
# 编译期插桩（`tinyactor build --cov`，上游 docs/coverage-design.md）量 TA 程序
# 覆盖率，一条命令跑完并出报告。
#
# 做的事：
#   1. 预检 —— 真编一段 canary：`build --cov` + 跑它 + 拿到**非零**计数。
#      工具链不支持插桩 / 没写 .covmap / dump 没落盘 ⇒ 响亮非零失败（绝不静默
#      退化成「全 0」或明文模式）。
#   2. 把 app/main.tabc 现编成插桩版（tty driver 镜像由 test/lib/driver_image.sh
#      的既有缓存路径现编，缓存落到 coverage/ta/work/tty-drivers ⇒ 也是插桩版）。
#   3. 跑分组：默认 `ta@1/6 … ta@6/6`（6 shard **并发**）+ `golden` + `replay`
#      + `tty`（顺序）。`COV_TA_GROUPS` 可覆盖（空格分隔）。
#   4. 成功后合并、出 coverage/ta/report.txt 与 coverage/ta/misses.txt。
#   5. **无论成功/失败/中断**（EXIT/INT/TERM/HUP）都还原明文 app/main.tabc 与
#      .build/main.tabc.src，并清掉 app//test/ 里的 *.covmap / 临时镜像。
#
# 除 coverage/（已 .gitignore）外，工作树不留任何痕迹。
#
# 环境变量：
#   COV_TA_GROUPS  覆盖分组列表（默认 "ta@1/6 ta@2/6 ta@3/6 ta@4/6 ta@5/6 ta@6/6 golden replay tty"）
#   COV_TA_MIN     app/ 函数覆盖率下限（百分比，如 95）；不设 = 只报告不卡
#   TINYACTOR      真工具链（树根或 <root>/tinyactor；默认 = lock sha 的安装根）
#
# 不满意退路：TA_COV_REAL_TREE=<树根> 直接点名真工具链树。
set -u

_sh=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 3
. "$_sh/common.sh"
REPO=$(CDPATH= cd -- "$_sh/../.." && pwd) || exit 3
OUT=$REPO/coverage/ta          # 唯一的输出根（固定：只许写这里）
COV_SEL=${COV_TA_GROUPS:-"ta@1/6 ta@2/6 ta@3/6 ta@4/6 ta@5/6 ta@6/6 golden replay tty"}
cd "$REPO" || exit 3

command -v python3 >/dev/null 2>&1 || cov_die "需要 python3（合并/报告用；只依赖标准库）"

# ---- 0. 真工具链（锁定的那棵树） ------------------------------------------
if [ -n "${TA_COV_REAL_TREE:-}" ]; then
    REAL_TREE=$TA_COV_REAL_TREE
elif [ -n "${TINYACTOR:-}" ]; then
    # 与 Makefile / scripts/adme 的二义消解同源：<X>/tavm 存在 ⇒ X 是树根
    if [ -e "$TINYACTOR/tavm" ]; then REAL_TREE=$TINYACTOR
    elif [ -e "$(dirname -- "$TINYACTOR")/tavm" ]; then REAL_TREE=$(dirname -- "$TINYACTOR")
    else REAL_TREE=$TINYACTOR; fi
else
    REAL_TREE=$(cov_real_tree) || cov_die "找不到锁定的工具链（TINYACTOR 未设，且 $0 附近没有 tinyactor.lock；设 TA_COV_REAL_TREE / TINYACTOR）"
fi
[ -d "$REAL_TREE" ] || cov_die "工具链树不存在: $REAL_TREE"
REAL_TREE=$(CDPATH= cd -- "$REAL_TREE" && pwd)
[ -x "$REAL_TREE/tinyactor" ] || cov_die "$REAL_TREE/tinyactor 不存在或不可执行"
[ -x "$REAL_TREE/tavm" ] || cov_die "$REAL_TREE/tavm 不存在或不可执行"
[ -f "$REAL_TREE/lib/bootstrap.tabc" ] || cov_die "$REAL_TREE/lib/bootstrap.tabc 缺失（不是完整的工具链安装根）"
_ver=$("$REAL_TREE/tinyactor" --version 2>/dev/null | head -1)
echo "  COV   toolchain: $REAL_TREE ($_ver)"

# ---- 1. 预检：真跑一遍 canary（fail-loud）---------------------------------
# 只测「文件在不在」不够：不支持 `--cov` 的 CLI 会忽略它（静默出明文镜像 ⇒
# 全 0 假数字）。所以这里要求三件都成立：真的编出 .covmap、真的跑起来、
# 真的落下一份**非零**计数 dump。
PF=$(mktemp -d "${TMPDIR:-/tmp}/covta-preflight.XXXXXX") || cov_die "建不了预检临时目录"
printf 'fn canary(a) { a + 1 }\nfn main() { print(canary(1)) }\n' > "$PF/canary.ta" ||
    cov_die "写不了 $PF/canary.ta"
if ! TA_COV_DIR=$PF TA_COV_REAL_TREE=$REAL_TREE "$_sh/tinyactor" build "$PF/canary.ta" "$PF/canary.tabc" > "$PF/build.log" 2>&1; then
    cat "$PF/build.log" >&2
    rm -rf "$PF"
    cov_die "预检失败: '$REAL_TREE/tinyactor build --cov' 跑不通 —— 这版工具链不支持编译期插桩，覆盖率无从谈起（拒绝出假数字）"
fi
[ -s "$PF/canary.covmap" ] && rm -rf "$PF" && cov_die "预检失败: 插桩表漏在工作树 ($PF/canary.covmap)"
set -- "$PF"/maps/*.covmap
[ -s "$1" ] || { rm -rf "$PF"; cov_die "预检失败: 'build --cov' 成功退出但没有写出插桩表 —— 这版工具链不支持编译期插桩"; }
if ! got=$(TA_COV_DIR=$PF TA_COV_REAL_TREE=$REAL_TREE "$_sh/tinyactor" run "$PF/canary.tabc" 2> "$PF/run.err"); then
    cat "$PF/run.err" >&2
    rm -rf "$PF"
    cov_die "预检失败: 插桩镜像跑不起来（tavm rc≠0）"
fi
[ "$got" = 2 ] || { rm -rf "$PF"; cov_die "预检失败: 插桩镜像输出 '$got'，期望 2 —— 插桩把行为改坏了"; }
cnt=0
for f in "$PF"/raw/*/cov-*.cov; do
    [ -f "$f" ] || continue
    cnt=$((cnt + $(awk '{ s += $2 } END { print s + 0 }' "$f")))
done
[ "$cnt" -gt 0 ] || { rm -rf "$PF"; cov_die "预检失败: 插桩镜像跑完没有非零计数（TA_COV_DUMP_DIR 没生效？看 $PF/run.err）"; }
rm -rf "$PF"
echo "  COV   preflight: build --cov + dump OK (canary 计数 $cnt)"

# ---- 2. 输出根 + shim 树 ---------------------------------------------------
# `coverage/ta/` 是本脚本唯一的写入点（.gitignore 已含 coverage/）。
case "$OUT" in "$REPO"/coverage/ta) : ;; *) cov_die "内部错误: OUT=$OUT 不在 coverage/ta" ;; esac
rm -rf "$OUT"
mkdir -p "$OUT/maps" "$OUT/raw" "$OUT/img" "$OUT/logs" "$OUT/work/sig" "$OUT/work/tree" ||
    cov_die "建不了输出根 $OUT"

# shim 树 = 一个「长得像工具链安装根」的目录：tinyactor/tavm 是脚本/covta 里的
# shim，lib 是指向真工具链 lib 的符号链接（scripts/adme 与 Makefile 都按
# <树根>/{tinyactor,tavm,lib/bootstrap.tabc} 解析；lib 是链接 ⇒ find 不跟进去 ⇒
# 清单里只多出 shim 路径，真 lib 一个字节不动）。
TREE=$OUT/work/tree
cp "$_sh/common.sh" "$_sh/tinyactor" "$_sh/tavm" "$TREE/" || cov_die "装不了 shim 树 $TREE"
chmod +x "$TREE/tinyactor" "$TREE/tavm" || cov_die "chmod 失败: $TREE"
ln -s "$REAL_TREE/lib" "$TREE/lib" || cov_die "链不上 $TREE/lib -> $REAL_TREE/lib"

# ---- 3. 还原 + 清理（EXIT/INT/TERM/HUP 全部走到）-------------------------
PLAIN_IMG=          # 明文 app/main.tabc 的备份（动手之前先在 restore 里登记）
PLAIN_MAN=          # 明文 .build/main.tabc.src 的备份
KIDS=               # 并发 shard 的 pid（中断时收掉）
RESTORED=0
clean_residue() {
    for _d in "$REPO/app" "$REPO/test" "$REPO/.build" "$REPO"; do
        [ -d "$_d" ] || continue
        find "$_d" -maxdepth 1 -type f -name '*.covmap' -exec rm -f {} \; 2>/dev/null
        find "$_d" -maxdepth 1 -type f -name '.*.tabc*' -exec rm -f {} \; 2>/dev/null
    done
    return 0
}
restore() {
    [ "$RESTORED" -eq 1 ] && return 0
    RESTORED=1
    if [ -n "$PLAIN_IMG" ] && [ -f "$PLAIN_IMG" ]; then
        cp -p "$PLAIN_IMG" "$REPO/app/main.tabc" || \
            echo "cov-ta: 还原 app/main.tabc 失败（备份在 $PLAIN_IMG）" >&2
    fi
    if [ -n "$PLAIN_MAN" ] && [ -f "$PLAIN_MAN" ]; then
        cp -p "$PLAIN_MAN" "$REPO/.build/main.tabc.src" 2>/dev/null || true
    fi
    clean_residue
    return 0
}
on_signal() { # $1 = 信号名
    trap '' INT TERM HUP
    echo "cov-ta: 收到 SIG$1 —— 收掉子进程并还原明文 app/main.tabc" >&2
    for _p in $KIDS; do kill -TERM "$_p" 2>/dev/null; done
    _n=0
    while [ "$_n" -lt 10 ]; do
        _left=$(jobs -p 2>/dev/null | wc -l | tr -d ' ')
        [ "$_left" = 0 ] && break
        sleep 0.3
        _n=$((_n + 1))
    done
    for _p in $KIDS; do kill -KILL "$_p" 2>/dev/null; done
    wait 2>/dev/null
    restore
    trap - EXIT
    case "$1" in
    INT) exit 130 ;;
    TERM) exit 143 ;;
    *) exit 129 ;;
    esac
}
trap 'restore' EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

if [ ! -f "$REPO/app/main.tabc" ]; then
    cov_die "app/main.tabc 不存在 —— 先 make（覆盖率跑的是同一个镜像的插桩版）"
fi
cp -p "$REPO/app/main.tabc" "$OUT/work/plain-main.tabc" || cov_die "备份不了 app/main.tabc"
PLAIN_IMG=$OUT/work/plain-main.tabc
if [ -f "$REPO/.build/main.tabc.src" ]; then
    cp -p "$REPO/.build/main.tabc.src" "$OUT/work/plain-manifest.src" || cov_die "备份不了 .build/main.tabc.src"
    PLAIN_MAN=$OUT/work/plain-manifest.src
fi

# ---- 4. 插桩 app 镜像（Makefile 的 $(IMAGE) 规则 ⇒ 走 shim 的 build --cov）----
echo "  COV   building instrumented app/main.tabc"
if ! env -u MAKEFLAGS -u MFLAGS \
        TA_COV_DIR=$OUT TA_COV_REAL_TREE=$REAL_TREE TA_SIG_CACHE_DIR=$OUT/work/sig/main \
        make -s -B TINYACTOR="$TREE" TA_LOOSE=1 app/main.tabc; then
    cov_die "插桩镜像构建失败（make -B TINYACTOR=$TREE app/main.tabc）"
fi
[ -f "$OUT/maps/$(cov_md5 "$REPO/app/main.tabc").covmap" ] ||
    cov_die "插桩镜像 $REPO/app/main.tabc 没有配套插桩表 —— 构建退化成了明文？"

# ---- 5. 分组 ---------------------------------------------------------------
# 每个分组独立进程：ta@<i>/<n> 并发（各自一把 TA_SIG_CACHE_DIR —— tinyactor
# CLI 的签名缓存默认落在工具链安装根里，并发写会打架），其余顺序跑。
# TINYACTOR 传 shim 树根形态里的 CLI（= test/run_all.sh 与会话 launcher 的约定）；
# scripts/adme 会自己从它取树根（shim）⇒ 起的 VM 也是插桩的。
# ADME_TTY_DRIVER_DIR 必须**相对路径**（driver_image.sh 会拼 $PWD）。
one_group() { # $1 = 分组 token, $2 = 日志名（不含路径）
    mkdir -p "$OUT/work/sig/$2" || return 3
    (
        cd "$REPO" || exit 3
        TA_COV_DIR=$OUT TA_COV_REAL_TREE=$REAL_TREE \
        TINYACTOR=$TREE/tinyactor \
        TA_SIG_CACHE_DIR=$OUT/work/sig/$2 \
        ADME_TTY_DRIVER_DIR=coverage/ta/work/tty-drivers \
        sh test/run_all.sh "$1"
    ) > "$OUT/logs/$2.log" 2>&1
}
tag_of() { printf '%s' "$1" | tr '/@' '__'; }

RC_ALL=0
note_group() { # $1 = token, $2 = 日志名, $3 = rc
    printf '  GROUP %-12s rc=%s  (%s)\n' "$1" "$3" "coverage/ta/logs/$2.log"
    [ "$3" -eq 0 ] || RC_ALL=1
}

PAR_PIDS=""
PAR_TOKENS=""
for g in $COV_SEL; do
    case "$g" in
    ta@*)
        t=$(tag_of "$g")
        one_group "$g" "$t" &
        PAR_PIDS="$PAR_PIDS $!"
        PAR_TOKENS="$PAR_TOKENS $g"
        ;;
    esac
done
KIDS=$PAR_PIDS
set -- $PAR_TOKENS
for p in $PAR_PIDS; do
    wait "$p"
    rc=$?
    note_group "$1" "$(tag_of "$1")" "$rc"
    shift
done
KIDS=""

for g in $COV_SEL; do
    case "$g" in
    ta@*) continue ;;
    esac
    t=$(tag_of "$g")
    one_group "$g" "$t"
    note_group "$g" "$t" "$?"
done

# ---- 6. 还原工作树，再出报告 ----------------------------------------------
# 先还原（明文镜像必须在上报之前就位：报告失败也不许把工作树留在插桩态）。
restore
echo "  COV   app/main.tabc restored (plain, md5 $(cov_md5 "$REPO/app/main.tabc"))"

python3 "$_sh/report.py" "$OUT" "$OUT/report.txt" "$OUT/misses.txt"
REPORT_RC=$?
[ "$REPORT_RC" -eq 0 ] || RC_ALL=1

if [ "$RC_ALL" -eq 0 ]; then
    echo "coverage-ta: OK — coverage/ta/report.txt + coverage/ta/misses.txt"
else
    echo "coverage-ta: FAILED (见上面各分组 rc 与 report 输出；日志在 coverage/ta/logs/)" >&2
fi
exit "$RC_ALL"