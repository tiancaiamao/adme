# scripts/covta/common.sh — TA 覆盖率 shim 的共用片段（被同目录的
# tinyactor / tavm 两个 shim source；两份 shim 都只在 **exec 之前** 做事）。
#
# 环境契约（scripts/covta/run.sh 会设好；手工调试也可以自己设）：
#   TA_COV_DIR        覆盖率输出根（必需）。布局：
#                       maps/<tag>.covmap            每个插桩镜像的 id→位置 表
#                       raw/<tag>.<uniq>/cov-*.cov  那次运行的计数 dump
#                       img/<key>.tabc              `run <src.ta>` 现编的插桩镜像
#                     <tag> = **镜像字节的 md5**（镜像会被 mv 改名，内容不变 ⇒ 还认得；
#                     覆盖率 id 是**镜像局部**的，所以配对只能靠内容，不能靠名字/路径）
#   TA_COV_REAL_TREE  锁定的真工具链树根。缺省 = 按 tinyactor.lock 的 sha7 推
#                     $HOME/tools/ta-<sha7>（与 Makefile / scripts/adme /
#                     test/run_all.sh 的默认值**同源**，改一处必须同步另三处）。
#
# 为什么 shim 必须 **exec**（不是 fork 一个子进程再等它）：
#   test/tty_m3_9p.sh 的 L9 断言（SIGINT/SIGTERM 走 VM 既有退出路径 ⇒ atexit 删掉
#   自己绑的 socket）依赖「`$!` 就是 VM 本身」——scripts/adme 是 exec tavm 的。
#   中间夹一层 wrapper 进程，信号只到 wrapper、VM 收不到（sh 等子进程时不会转发），
#   wrapper 被 KILL 后 VM 变孤儿，socket 永远不删 ⇒ L9 两条断言假红。
#   所以这里只在 exec **之前** 定 TA_COV_DUMP_DIR，运行后没有任何收尾动作。

cov_die() { echo "cov-ta: $*" >&2; exit 3; }

# 真工具链树根（stdout）。
cov_real_tree() {
    if [ -n "${TA_COV_REAL_TREE:-}" ]; then
        printf '%s\n' "$TA_COV_REAL_TREE"
        return 0
    fi
    _d=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || return 1
    while [ "$_d" != "/" ] && [ ! -f "$_d/tinyactor.lock" ]; do _d=$(dirname -- "$_d"); done
    [ -f "$_d/tinyactor.lock" ] || return 1
    _sha7=$(awk -F'\t' '$1 == "tinyactor" { print substr($4, 1, 7); exit }' \
        "$_d/tinyactor.lock" 2>/dev/null)
    [ -n "$_sha7" ] || return 1
    printf '%s\n' "$HOME/tools/ta-$_sha7"
}

# $1 = 文件；stdout = 十六进制 md5（macOS md5 / 其它 md5sum，只用 POSIX 工具链）
cov_md5() {
    if command -v md5sum >/dev/null 2>&1; then
        md5sum < "$1" | awk '{ print $1 }'
    else
        md5 -q "$1"
    fi
}

# $1 = 镜像；给这个镜像打一个**全新**的 dump 目录路径到 stdout（还没人往里面写）。
# 镜像没有配套插桩表（明文镜像 / TA_COV_DIR 未设）⇒ rc 1，调用方原样透传。
cov_dump_dir() {
    _img=$1; _out=${TA_COV_DIR:-}
    [ -n "$_out" ] || return 1
    [ -f "$_img" ] || return 1
    _tag=$(cov_md5 "$_img") || return 1
    [ -f "$_out/maps/$_tag.covmap" ] || return 1
    mkdir -p "$_out/raw" || return 1
    mktemp -d "$_out/raw/$_tag.XXXXXX"
}