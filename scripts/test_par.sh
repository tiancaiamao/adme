#!/bin/sh
# scripts/test_par.sh — 本地并行全套（= `make test` 的分组切片并发跑，只是
# 不插桩）。CI 靠矩阵把切片拆到多个 job 并行；本地没有矩阵，这个脚本做同一
# 件事：一条命令、同样跑全量、耗时从「串行一轮」降到「最慢一片」。
#
# 分组：默认 ta@1/6..6/6 + tty@1/4..4/4 + golden + contrib + replay + bench
#       —— 与 `make test` 的 TEST_GROUPS 全量互斥划分一致（各片合起来 = 全量，
#       不跳过任何案例）。TEST_PAR_GROUPS 可覆盖（token 语义同 test/run_all.sh，
#       例如 TEST_PAR_GROUPS='ta@1/2 ta@2/2 golden'）。
# 尾段（默认 replay）：TEST_PAR_DEFER 里的组**不**跟其它组并发，等前面的都跑完
#       再顺序跑 —— replay 是 `scripts/adme --virtual --replay` 的帧数契约
#       （burst-1k 1002 帧 / m0-async-race 终态），CPU 抢满时帧合并会变（实测：
#       14 组并发下 burst-1k 1000≠1002），必须低负载跑。置空可关掉尾段。
# 日志：.build/test-par/<tag>.log（.build/ 已 .gitignore）；stdout 逐组 rc + 用时 +
#       失败组的尾巴；退出码 = 任一组非零 ⇒ 1。
# 工具链：TINYACTOR 环境变量照旧（`make test_par` 会传 $(TA_CLI)）。
set -u
_sh=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 3
REPO=$(CDPATH= cd -- "$_sh/.." && pwd) || exit 3
cd "$REPO" || exit 3

OUT=.build/test-par
rm -rf "$OUT"
mkdir -p "$OUT" || exit 3

PAR_GROUPS=${TEST_PAR_GROUPS:-"ta@1/6 ta@2/6 ta@3/6 ta@4/6 ta@5/6 ta@6/6 tty@1/4 tty@2/4 tty@3/4 tty@4/4 golden contrib replay bench"}
PAR_DEFER=${TEST_PAR_DEFER-replay}

t0=$(date +%s)
tag_of() { printf '%s' "$1" | tr '/@' '__'; }
RC_ALL=0

# 跑一个组（token 同 test/run_all.sh），日志/用时落 $OUT/<tag>.{log,time}，
# 打印一行 rc + 用时；非零时把日志尾巴也打出来。
run_one() {
    _g=$1
    _tag=$(tag_of "$_g")
    mkdir -p "$OUT/sig/$_tag" || exit 3
    _s=$(date +%s)
    # 并发 shard 各自一把 TA_SIG_CACHE_DIR：tinyactor CLI 的签名缓存默认落在
    # 工具链安装根里，并发写会打架（同 scripts/covta/run.sh 的理由）。
    TA_SIG_CACHE_DIR=$REPO/$OUT/sig/$_tag sh test/run_all.sh "$_g" \
        > "$OUT/$_tag.log" 2>&1
    _rc=$?
    printf '%s\n' "$(( $(date +%s) - _s ))" > "$OUT/$_tag.time"
    printf '  GROUP %-10s rc=%s %5ss  (%s)\n' "$_g" "$_rc" "$(cat "$OUT/$_tag.time")" "$OUT/$_tag.log"
    if [ "$_rc" -ne 0 ]; then
        RC_ALL=1
        echo "  --- tail $OUT/$_tag.log ---"
        tail -n 5 "$OUT/$_tag.log" | sed 's/^/  | /'
    fi
    return "$_rc"
}

# 第一批：并发跑（每组一个后台子壳，各自 run_one）。
PIDS=""
TOKS=""
DEFER=""
for g in $PAR_GROUPS; do
    case " $PAR_DEFER " in
        *" $g "*)
            DEFER="$DEFER $g"
            continue
            ;;
    esac
    ( run_one "$g" ) &
    PIDS="$PIDS $!"
    TOKS="$TOKS $g"
done

# 等第一批收齐：rc 由 wait 的状态汇总（子壳里设不了父壳的 RC_ALL）。
for p in $PIDS; do
    wait "$p" || RC_ALL=1
done

# 第二批：低负载尾段，顺序跑。
for g in $DEFER; do
    run_one "$g"
done

t1=$(date +%s)
if [ "$RC_ALL" -eq 0 ]; then
    echo "test_par: OK ($((t1 - t0))s) — 每组日志在 $OUT/"
else
    echo "test_par: FAILED ($((t1 - t0))s) — 见上面失败组的日志尾巴 / $OUT/" >&2
fi
exit "$RC_ALL"