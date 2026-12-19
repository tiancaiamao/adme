#!/bin/sh
# test/run_all.sh — the delivery suite runner (task B3: groups + known-red
# baseline). Normally you do not call this directly: `make test` runs every
# group, `make test_<group>` runs one — no env-var knowledge needed.
#
# Usage:
#   sh test/run_all.sh                # all groups (same as `make test`)
#   sh test/run_all.sh ta golden      # only the named groups
#   sh test/run_all.sh 'ta@1/3'       # ta 组切片 I/N（CI 矩阵并行用；切片合起来 = 全量）
#   sh test/run_all.sh 'tty@1/4'      # tty 组切片 I/N（同上；可和 ta@ 一起给）
#   TA_PAR=4 sh test/run_all.sh ta@1/5  # ta 片内并发 4（CI 用；默认 1 = 串行）
#   TA_MERGE=0 sh test/run_all.sh ta    # ta 逐案编译（默认 1 = 合并编译成一个 image）
#   GROUP_PAR=0 sh test/run_all.sh ta tty replay   # 组间串行（默认 1 = 并行的组件各起子进程）
#   GR_DEFER_GROUPS='replay bench'                  # 不进并发批的低负载组（默认 replay bench）
#
# Groups are an EXCLUSIVE partition (every case runs exactly once):
#   ta      test/*_test.ta minus the golden one
#   golden  test/screen_test.ta (compares against test/golden/*.txt)
#   tty     the real-pty scripts (count asserted by the m1 group's tripwire;
#           readiness handshake: test/lib/pty_drive.py)
#   contrib user-side contrib scripts with fake CLI/ai/pbcopy shims
#   replay  test/replay/*.jsonl (plain mode)
#   bench   bench-1mb.jsonl --bench + test/bench_10mb.sh
#
# Known-red baseline (test/known_red.txt) — an AUDITABLE list of case ids that
# are known to fail today, so `make test` can be a release gate without
# pretending the reds are green. Every case is still run with the SAME pass
# criterion (nothing is skipped, no assertion is relaxed):
#   PASS        -> counted
#   known red   -> run, reported as "KNOWN-RED <id>", not a failure
#   NEW RED     -> run, reported as "FAIL", rc=1 and named in the summary
# A baseline entry that passes this run is called out as INFO (probably fixed:
# delete the line). The summary always prints "known red N / new red M".
#
# Override the tinyactor CLI with TINYACTOR=/path/to/tinyactor (both shapes
# work: the CLI path or the toolchain tree root）。缺省 = lock sha 安装根里的
# tinyactor CLI（见下面 TINYACTOR 那行）—— case_ta 直接执行它（`$TINYACTOR run`），
# 所以缺省必须是**二进制**而不是根目录；make 侧 TEST_ENV 传的也是 $(TA_CLI)。
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 1

# 默认工具链 = lock sha 的安装根下的 tinyactor CLI（与 Makefile、scripts/adme
# **三处同源**，改一处必须同步另两处）；多版本并存：一个安装根一个 ta-<sha7>
# 目录，互不覆盖。
TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)/tinyactor}"
# C2: tty cases get an empty HOME (below), so resolve the toolchain against the
# real HOME first and make it absolute before that override takes effect.
case "$TINYACTOR" in
    /*) ;;
    *) TINYACTOR=$(CDPATH= cd -- "$(dirname -- "$TINYACTOR")" && pwd)/$(basename -- "$TINYACTOR") ;;
esac
export TINYACTOR
if [ ! -x "$TINYACTOR" ]; then
    echo "error: tinyactor not found or not executable: $TINYACTOR" >&2
    echo "hint:  TINYACTOR=/path/to/tinyactor sh test/run_all.sh $*" >&2
    exit 2
fi

# TA_PAR：ta 组**片内**并发度（默认 1 = 串行，行为不变）。CI 每个 job 只有
# 一个 ta 片，串行会把每个案例里 quiesce 的等待（250ms 一档，全套 ≈1000 次）
# 串联起来；并发让一个案例的等待与另一个案例的编译互相重叠。
TA_PAR="${TA_PAR:-1}"
case "$TA_PAR" in
    ''|*[!0-9]*) echo "error: TA_PAR must be a positive integer (got '$TA_PAR')" >&2; exit 2 ;;
esac
[ "$TA_PAR" -ge 1 ] || { echo "error: TA_PAR must be >= 1 (got '$TA_PAR')" >&2; exit 2; }

# TA_MERGE：ta 组合并编译（默认 1）。每个 test/*_test.ta 都是独立程序，逐案
# `tinyactor run` 等于把 adme 模块 typecheck 一遍又一遍（固定成本 ~21s，实测
# 与测试文件大小无关）。测试文件只有 fn/type/import/pub/const、没有顶层语句
# ⇒ 可以把整片合成一个 runner（import 每个测试模块，argv 选案例），编译一次
# 得到一个 image，再用参数逐个跑；每案仍是独立进程，隔离与判据都不变。
# =0 退回逐案编译的老路（编译是单线程的，合并后每片只付一次）。
# 测试文件的 main 必须是 `pub fn main()`（61 个 test/*_test.ta 已全是）—— 跨模块
# 调用只认 pub 导出。
TA_MERGE="${TA_MERGE:-1}"
case "$TA_MERGE" in
    ''|*[!0-9]*) echo "error: TA_MERGE must be 0 or 1 (got '$TA_MERGE')" >&2; exit 2 ;;
esac

ALL_GROUPS="ta golden tty contrib replay bench"
if [ "$#" -eq 0 ]; then
    SELECTED="$ALL_GROUPS"
else
    SELECTED="$*"
fi
for g in $SELECTED; do
    ok=0
    for k in $ALL_GROUPS; do
        [ "$g" = "$k" ] && ok=1
    done
    [ "$g" = "m1" ] && ok=1    # meta-group: the M1 subset, selected alone
    case "$g" in ta@*|tty@*) ok=1 ;; esac    # ta@I/N、tty@I/N: 组切片（下面解析，非法值 fail-loud）
    if [ "$ok" -eq 0 ]; then
        echo "error: unknown group '$g' (known: $ALL_GROUPS)" >&2
        exit 2
    fi
done
# 解析 ta@I/N、tty@I/N 切片（CI 矩阵把组拆到多个 job 并行；本地缺省不切片）。
# 切片分配 = 体积降序的 round-robin（见 by_size_desc）：两类组的单文件耗时都是
# 重尾，先摊重的再轮转轻的，各片总耗时比按名字轮转匀得多。
# 非法值（非数字、越界）fail-loud，静默全跑会让 CI 假装并行了。
TA_CHUNK_I="" TA_CHUNK_N="" TTY_CHUNK_I="" TTY_CHUNK_N=""
for g in $SELECTED; do
    case "$g" in
        ta@*|tty@*)
            kind="${g%%@*}"
            i="${g#*@}"; n="${i#*/}"; i="${i%%/*}"
            case "$i$n" in *[!0-9]*) echo "error: bad slice '$g' (want $kind@I/N, I=1..N)" >&2; exit 2 ;; esac
            [ "$n" -ge 1 ] && [ "$i" -ge 1 ] && [ "$i" -le "$n" ] || { echo "error: bad slice '$g' (want 1<=I<=N)" >&2; exit 2; }
            if [ "$kind" = ta ]; then TA_CHUNK_I="$i" TA_CHUNK_N="$n"
            else TTY_CHUNK_I="$i" TTY_CHUNK_N="$n"; fi
            ;;
    esac
done

# by_size_desc <file...>：按字节数降序（同尺寸按名字）打印文件。切片用 LPT：
# 大的先摊（shard 分配 idx % N），小的补位。
by_size_desc() {
    for bs_f in "$@"; do
        [ -f "$bs_f" ] || continue
        printf '%s\t%s\n' "$(wc -c < "$bs_f" | tr -d ' ')" "$bs_f"
    done | sort -k1,1nr -k2,2 | awk -F'\t' '{print $2}'
}
selected() { for g in $SELECTED; do [ "$g" = "$1" ] && return 0; done; return 1; }

KNOWN_RED_FILE=test/known_red.txt
KNOWN="$(awk '{ sub(/#.*/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "") print }' "$KNOWN_RED_FILE" 2>/dev/null)"
is_known() { printf '%s\n' "$KNOWN" | grep -qxF "$1"; }

RESULTS=""
record() { RESULTS="$RESULTS$1 $2
"; }

# ta_gen_runner <out.ta> <test file>... ：生成合并 runner 的源码。
# 形状：import 每个测试模块（adme:<path without .ta>）+ main() 按 argv[1] 分派，
# 命中就调该模块的 main() 再 os.exit(0)（不然会落到后面的分支 / 报未知案例）。
ta_gen_runner() {
    _out="$1"; shift
    {
        printf 'import "tinyactor:lib/os"\n'
        printf 'import "tinyactor:lib/str"\n'
        for f in "$@"; do
            printf 'import "adme:%s"\n' "${f%.ta}"
        done
        printf 'fn main() {\n'
        printf '  let sel = match os.args() { cons(_, cons(x, _)) -> x; _ -> "" }\n'
        for f in "$@"; do
            _b=$(basename "$f" .ta)
            printf '  if str.eq(sel, "%s") {\n    %s.main()\n    os.exit(0)\n  }\n' "$_b" "$_b"
        done
        printf '  print("ta-runner: unknown case " <> sel)\n'
        printf '  os.exit(2)\n'
        printf '}\n'
    } > "$_out"
}

# ---- case runners --------------------------------------------------------
# .ta: exit 0 AND a bare PASS line (tinyactor harness convention: FAIL detail
# lines never hide behind a zero exit).
# ta_verdict 单列出来：并发跑时判定只能回到父壳做（record 写的是父壳的
# RESULTS，子壳里改不到），串行路径也走它，两条路径一个判据。
ta_verdict() { # $1 = case id, $2 = output file, $3 = exit status
    cat "$2"
    if [ "$3" -ne 0 ]; then
        echo "FAIL $1 (exit $3)"
        record red "$1"
    elif ! grep -q '^PASS$' "$2"; then
        echo "FAIL $1 (no PASS line)"
        record red "$1"
    else
        record pass "$1"
    fi
}
case_ta() { # $1 = path, $2 = case id
    _ct_out=$(mktemp "${TMPDIR:-/tmp}/adme-ta-case.XXXXXX") || exit 1
    "$TINYACTOR" run "$1" > "$_ct_out" 2>&1
    st=$?
    ta_verdict "$2" "$_ct_out" "$st"
    rm -f "$_ct_out"
}

# .sh: exit 0 = PASS. Exit 77 = "an unverified part of this script could not
# run" (no pty etc.) and is reported as FAIL on purpose: an unverified part
# must never look green.
case_sh() { # $1 = script, $2 = case id
    if sh "$1"; then
        record pass "$2"
    else
        st=$?
        if [ "$st" -eq 77 ]; then
            echo "FAIL $2 (SKIP: unverified part did not run — see above)"
        else
            echo "FAIL $2 (exit $st)"
        fi
        record red "$2"
    fi
}

# pty_ready_summary: 一次整跑的「就绪」体检 —— 多少个 session、几个重试过、
# 就绪耗时 min/median/max（median = 排序后第 ceil(n/2) 个样本，样本 = 每个真
# pty session 从 spawn 到 alt-screen+首帧的 monotonic 秒数）。没有样本就明说。
pty_ready_summary() { # $1 = stats file
    st="$1"
    [ -f "$st" ] || return 0
    ns=$(grep -c 'READY' "$st" 2>/dev/null || true)
    nr=$(grep -c 'RETRY' "$st" 2>/dev/null || true)
    [ -n "$ns" ] || ns=0
    [ -n "$nr" ] || nr=0
    if [ "$ns" -eq 0 ]; then
        echo "== tty readiness: no session reported READY (0 samples) — see the case logs"
        return 0
    fi
    vals=$(grep 'READY' "$st" | sed -n 's/.* t=\([0-9.]*\)s.*/\1/p' | sort -n)
    mid=$(( (ns + 1) / 2 ))
    echo "== tty readiness: ${ns} session(s), ${nr} retried; min=$(printf '%s\n' "$vals" | sed -n '1p')s median=$(printf '%s\n' "$vals" | sed -n "${mid}p")s max=$(printf '%s\n' "$vals" | sed -n "${ns}p")s"
}

# case_sh_tmo: case_sh + an OUTER per-script hard timeout (M1-T5b OPEN-GAP:
# eval-m1-t3 §11 — a wedged pty session used to hang the whole tty group;
# pty_drive.py now reaps bounded, this is the belt to its suspenders).
# The wrapper runs the script in its own session (setsid) so the kill takes
# the whole tree (script + pty_drive + tavm), reports the timeout loudly and
# returns 124 = red; the runner moves on to the next case. Default 240s (>
# pty_drive's own 120s session timeout, so the inner layer fires first);
# TTY_HARD_TMO=<s> overrides.
case_sh_tmo() { # $1 = script, $2 = case id
    lim="${TTY_HARD_TMO:-240}"
    if ! command -v python3 >/dev/null 2>&1; then
        case_sh "$1" "$2"      # no python3: tty scripts need it anyway
        return
    fi
    errtmp="${TMPDIR:-/tmp}/adme-tty-$$.err"
    : > "$errtmp"
    st0=0
    case "${ADME_PTY_STATS:-}" in
        "") ;;
        *) [ -f "$ADME_PTY_STATS" ] && st0=$(wc -l < "$ADME_PTY_STATS" | tr -d ' ') ;;
    esac
    python3 -c '
import os, signal, subprocess, sys, time
lim, cmd = float(sys.argv[1]), sys.argv[2:]
p = subprocess.Popen(cmd, preexec_fn=os.setsid)
# T2-FIX2 §C: monotonic, not wall clock -- a host sleep used to make this
# report "HARD TIMEOUT after 986s" against a 240s budget.
t0 = time.monotonic()
while p.poll() is None and time.monotonic() - t0 < lim:
    time.sleep(0.25)
if p.poll() is None:
    print("HARD TIMEOUT after %.0fs: %s" % (time.monotonic() - t0, " ".join(cmd)),
          file=sys.stderr)
    try:
        os.killpg(os.getpgid(p.pid), signal.SIGTERM)
    except OSError:
        pass
    for _ in range(20):
        if p.poll() is not None:
            break
        time.sleep(0.1)
    if p.poll() is None:
        try:
            os.killpg(os.getpgid(p.pid), signal.SIGKILL)
        except OSError:
            pass
        # bounded reap (T5b-fix2 F3): a SIGKILLed child can still be stuck in
        # an uninterruptible state (eval-m1-t3 §11 class) — never wait for it
        # unboundedly; report and take the 124 either way.
        reaped = False
        for _ in range(50):
            if p.poll() is not None:
                reaped = True
                break
            time.sleep(0.1)
        if not reaped:
            print("TIMEOUT-WRAPPER: child survived SIGKILL (uninterruptible); "
                  "not waiting for it", file=sys.stderr)
    sys.exit(124)
sys.exit(p.returncode)
' "$lim" sh "$1" 2>"$errtmp"
    st=$?
    [ -f "$errtmp" ] && cat "$errtmp" >&2
    rtry=$(grep -c 'pty_drive: RETRY' "$errtmp" 2>/dev/null || true)
    [ -n "$rtry" ] || rtry=0
    # pty 脚本把 pty_drive 的 stderr 收进自己的临时目录 ⇒ 从 stats 文件补看
    case "${ADME_PTY_STATS:-}" in
        "")
            ;;
        *)
            if [ -f "$ADME_PTY_STATS" ]; then
                delta=$(sed -n "$((st0 + 1)),\$p" "$ADME_PTY_STATS")
                if [ -n "$delta" ]; then
                    printf '%s\n' "$delta" | sed 's/^/  pty: /'
                    dretry=$(printf '%s\n' "$delta" | grep -c 'RETRY' || true)
                    [ -n "$dretry" ] || dretry=0
                    rtry=$((rtry + dretry))
                fi
            fi
            ;;
    esac
    rm -f "$errtmp"
    if [ "$st" -eq 124 ]; then
        echo "FAIL $2 (outer hard timeout ${lim}s — the script hung; pty tree killed)"
        record red "$2"
        return
    fi
    if [ "$st" -eq 0 ]; then
        # T2-FIX2 §C: 重试必须看得见 —— 绿是第一次绿还是重试绿的。
        if [ "$rtry" -gt 0 ]; then
            echo "RETRY $2 (ready handshake needed $rtry retry/retries: green was NOT first-try)"
        else
            echo "FIRST-TRY $2 (ready handshake succeeded on attempt 1)"
        fi
        record pass "$2"
    elif [ "$st" -eq 77 ]; then
        echo "FAIL $2 (SKIP: unverified part did not run — see above)"
        record red "$2"
    else
        echo "FAIL $2 (exit $st)"
        record red "$2"
    fi
}

case_replay() { # $1 = fixture, $2 = case id
    if ./scripts/adme --virtual --replay "$1"; then
        record pass "$2"
    else
        echo "FAIL $2 (exit $?)"
        record red "$2"
    fi
}

# ---- 组间并发（GROUP_PAR，默认 1）----------------------------------------
# 切片之后一个 job 通常同时带着几个组（ta@3/5 + tty@3/4 + replay）：组与组之间
# 不共享状态（各起进程、各自的临时目录和 HOME、各自的结果行），串行只是历史
# 写法 —— 结果 tty 的 ~90s 全长在 ta 的后面。这里每组一个子进程并行跑，日志
# 落盘、收齐后回放（打印顺序 = 先并发批、再尾段），结果行经 $ADME_RESULTS_FILE
# 交回父壳，父壳按同一份 known-red 基线算总账。
# replay/bench 不进并发批（GR_DEFER_GROUPS，同 scripts/test_par.sh 的 PAR_DEFER
# 理由）：replay 是帧数契约（burst-1k 1002 帧），CPU 抢满时帧合并会变。
GROUP_PAR="${GROUP_PAR:-1}"
GR_DEFER_GROUPS="${GR_DEFER_GROUPS-replay bench}"
case "$GROUP_PAR" in
    ''|*[!0-9]*) echo "error: GROUP_PAR must be 0 or 1 (got '$GROUP_PAR')" >&2; exit 2 ;;
esac
GR_GATE_WAIT="${GR_GATE_WAIT-tty}"

# _gr_wait_gate <gate 文件> <ta 子壳 pid>：等到 gate 出现（ta 的编译段结束），
# 或 ta 子壳已经退出（编译失败/提前退出不该把别的组挂住）；上限 900×0.2s。
_gr_wait_gate() {
    [ -n "$2" ] || return 0
    _gw=0
    while [ ! -f "$1" ] && [ "$_gw" -lt 900 ]; do
        kill -0 "$2" 2>/dev/null || return 0
        _gw=$((_gw + 1))
        sleep 0.2
    done
    return 0
}

if [ "$GROUP_PAR" -eq 1 ] && [ -z "${ADME_GROUP_CHILD:-}" ]; then
    _n_grp=0
    for g in $SELECTED; do _n_grp=$((_n_grp + 1)); done
    if [ "$_n_grp" -ge 2 ]; then
        GR_DIR=.build/groups-par-$$
        mkdir -p "$GR_DIR" || exit 3
        GR_GATE="$GR_DIR/build.gate"      # ta 子壳编译段结束的信号（见下）
        GR_PAR_LIST=""
        GR_SERIAL_LIST=""
        for g in $SELECTED; do
            case " $GR_DEFER_GROUPS " in
                *" $g "*) GR_SERIAL_LIST="$GR_SERIAL_LIST $g" ;;
                *) GR_PAR_LIST="$GR_PAR_LIST $g" ;;
            esac
        done
        # 起子壳的次序：先 gate 写者（ta 组），再其余组；GR_GATE_WAIT 里的组
        # （默认 tty）等 gate 出现（或 ta 子壳已退出）才起。
        # 理由：一片的那 ~120s **编译段**吃满 1 核，而 pty 会话是时序敏感的
        # （ready 握手一命中就发键）；3 核被抢满时实测会话会卡到
        # session-timeout 判死（#26 的 tty_c3_hl 30s、#27 的 tty_exec_cwd 120s，
        # 各一次）。编译之后的**执行段**基本不占核（12 进程 49s 墙钟 / 1.1s
        # user，全在等 quiesce），所以 tty 与执行段照旧重叠。
        GR_PIDS=""
        GR_TA_PID=""
        for g in $GR_PAR_LIST; do
            case "$g" in
                ta|ta@*) ;;
                *) continue ;;
            esac
            _tg=$(printf '%s' "$g" | tr '/@' '__')
            date +%s > "$GR_DIR/$_tg.t0"
            ADME_GROUP_CHILD=1 ADME_RESULTS_FILE="$GR_DIR/$_tg.results" \
            ADME_BUILD_GATE="$GR_GATE" \
                sh "$ROOT/test/run_all.sh" "$g" > "$GR_DIR/$_tg.log" 2>&1 &
            GR_TA_PID="$!"
            GR_PIDS="$GR_PIDS $GR_TA_PID"
        done
        for g in $GR_PAR_LIST; do
            case "$g" in
                ta|ta@*) continue ;;          # 上面已经起了
            esac
            case " $GR_GATE_WAIT " in
                *" ${g%%@*} "*) _gr_wait_gate "$GR_GATE" "$GR_TA_PID" ;;
            esac
            _tg=$(printf '%s' "$g" | tr '/@' '__')
            date +%s > "$GR_DIR/$_tg.t0"
            ADME_GROUP_CHILD=1 ADME_RESULTS_FILE="$GR_DIR/$_tg.results" \
                sh "$ROOT/test/run_all.sh" "$g" > "$GR_DIR/$_tg.log" 2>&1 &
            GR_PIDS="$GR_PIDS $!"
        done
        for p in $GR_PIDS; do wait "$p" || true; done
        for g in $GR_SERIAL_LIST; do
            _tg=$(printf '%s' "$g" | tr '/@' '__')
            date +%s > "$GR_DIR/$_tg.t0"
            ADME_GROUP_CHILD=1 ADME_RESULTS_FILE="$GR_DIR/$_tg.results" \
                sh "$ROOT/test/run_all.sh" "$g" > "$GR_DIR/$_tg.log" 2>&1 || true
        done
        for g in $GR_PAR_LIST $GR_SERIAL_LIST; do
            _tg=$(printf '%s' "$g" | tr '/@' '__')
            if [ -f "$GR_DIR/$_tg.t0" ]; then
                echo "== group $g [$(( $(date +%s) - $(cat "$GR_DIR/$_tg.t0") ))s]"
            else
                echo "== group $g"
            fi
            cat "$GR_DIR/$_tg.log" 2>/dev/null || true
            if [ ! -f "$GR_DIR/$_tg.results" ]; then
                echo "FAIL group '$g' exited without reporting results — 见它上面的输出"
                echo "SUITE RED: group '$g' did not report"
                exit 2
            fi
            RESULTS="$RESULTS$(cat "$GR_DIR/$_tg.results")"
        done
        rm -f "$GR_DIR"/*.log "$GR_DIR"/*.results "$GR_DIR"/*.t0
        ADME_GROUPS_DONE=1
    fi
fi

if [ "${ADME_GROUPS_DONE:-0}" != 1 ]; then

# gate_open：ta 组的「编译段结束」信号，父壳的 _gr_wait_gate 等它（只有
# 组间并发且本壳是 ta 子壳时会设 ADME_BUILD_GATE；否则空操作）。
gate_open() {
    [ -n "${ADME_BUILD_GATE:-}" ] && : > "$ADME_BUILD_GATE"
    return 0
}

# ---- ta: every test/*_test.ta except the golden one ----------------------
if selected ta || [ -n "$TA_CHUNK_N" ]; then
            if [ "$TA_MERGE" -eq 1 ]; then _tamode="merge: 1 build"
    else _tamode="par $TA_PAR"; fi
    echo "== group ta: tinyactor unit tests (test/*_test.ta)${TA_CHUNK_N:+ [shard $TA_CHUNK_I/$TA_CHUNK_N]} [$_tamode]"
    TA_LIST=""
    idx=0
    for t in $(by_size_desc test/*_test.ta); do
        if [ "$t" = "test/screen_test.ta" ]; then
            continue    # golden group
        fi
        idx=$((idx + 1))
        if [ -n "$TA_CHUNK_N" ] && [ $((idx % TA_CHUNK_N)) -ne $((TA_CHUNK_I - 1)) ]; then
            continue    # 切片：体积降序轮转（列表 = 同一 by_size_desc，各 shard 一致）
        fi
        TA_LIST="$TA_LIST $t"
    done
    if [ "$TA_MERGE" -eq 1 ] && [ -n "$TA_LIST" ]; then
        # 合并编译：整片 build 一次，然后每个案例一个进程同时跑。跑段几乎不吃
        # CPU（实测 49s 墙钟 / 0.07s user，全是 quiesce 的等待）⇒ 窗口不设限。
        TA_DIR=.build/ta-merge-$$
        mkdir -p "$TA_DIR" || exit 3
        ta_gen_runner "$TA_DIR/runner.ta" $TA_LIST
        SIGD="${TA_SIG_CACHE_DIR:-$ROOT/.build/ta-sig}/merge"
        mkdir -p "$SIGD" || exit 3
        _t0=$(date +%s)
        TA_SIG_CACHE_DIR="$SIGD" "$TINYACTOR" build "$TA_DIR/runner.ta" "$TA_DIR/runner.tabc" \
            > "$TA_DIR/build.log" 2>&1
        _brc=$?
        if [ "$_brc" -ne 0 ]; then
            gate_open
            echo "FAIL ta: merged runner build failed (rc=$_brc) — TA_MERGE=0 可走逐案编译"
            sed 's/^/   /' "$TA_DIR/build.log"
            for t in $TA_LIST; do record red "ta:$t"; done
        else
            echo "== ta runner: $TA_DIR/runner.tabc built in $(( $(date +%s) - _t0 ))s"
            gate_open      # 编译段结束：等 gate 的组（tty）可以起了
            for t in $TA_LIST; do
                b=$(basename "$t" .ta)
                (
                    _ts0=$(date +%s)
                    "$TINYACTOR" run "$TA_DIR/runner.tabc" "$b" > "$TA_DIR/$b.out" 2>&1
                    echo $? > "$TA_DIR/$b.rc"
                    echo $(( $(date +%s) - _ts0 )) > "$TA_DIR/$b.time"
                ) &
            done
            wait
            for t in $TA_LIST; do
                b=$(basename "$t" .ta)
                echo "== $t  [$(cat "$TA_DIR/$b.time" 2>/dev/null)s]"
                ta_verdict "ta:$t" "$TA_DIR/$b.out" "$(cat "$TA_DIR/$b.rc" 2>/dev/null || echo 1)"
            done
        fi
        rm -f "$TA_DIR"/*.out "$TA_DIR"/*.rc "$TA_DIR"/*.time "$TA_DIR"/runner.ta \
              "$TA_DIR"/build.log "$TA_DIR"/runner.tabc
    elif [ "$TA_PAR" -le 1 ]; then
        gate_open          # 回退路径没有集中的编译段，不等（见 GR_GATE_WAIT）
        for t in $TA_LIST; do
            echo "== $t"
            case_ta "$t" "ta:$t"
        done
    else
        # 片内并发：每案一个后台子壳，输出/退出码落 $TA_DIR/<base>.{out,rc}；
        # 滚动窗口（等最老的那个）而不是按批等，长短案例互相补位。收齐后按
        # 原列表顺序回放输出并判定（输出顺序与串行一致，可读性不变）。
        gate_open          # 回退路径同上：逐案编译，不等
        TA_DIR=.build/ta-par-$$
        mkdir -p "$TA_DIR" || exit 3
        TA_PIDS=""
        TA_RUN=0
        TA_SLOT=0
        for t in $TA_LIST; do
            b=$(basename "$t")
            # 每个并发槽一把 TA_SIG_CACHE_DIR：签名缓存默认落工具链安装根,
            # 并发写会打架（同 scripts/test_par.sh 的理由）。槽固定 ⇒ 冷一次，
            # 之后同一槽内重用缓存。
            SIGD="${TA_SIG_CACHE_DIR:-$ROOT/.build/ta-sig}/s$TA_SLOT"
            mkdir -p "$SIGD" || exit 3
            (
                _ts0=$(date +%s)
                TA_SIG_CACHE_DIR="$SIGD" "$TINYACTOR" run "$t" > "$TA_DIR/$b.out" 2>&1
                echo $? > "$TA_DIR/$b.rc"
                echo $(( $(date +%s) - _ts0 )) > "$TA_DIR/$b.time"
            ) &
            if [ -z "$TA_PIDS" ]; then TA_PIDS="$!"; else TA_PIDS="$TA_PIDS $!"; fi
            TA_RUN=$((TA_RUN + 1))
            TA_SLOT=$((TA_SLOT + 1))
            [ "$TA_SLOT" -ge "$TA_PAR" ] && TA_SLOT=0
            if [ "$TA_RUN" -ge "$TA_PAR" ]; then
                wait "${TA_PIDS%% *}" || true
                TA_PIDS="${TA_PIDS#* }"
                TA_RUN=$((TA_RUN - 1))
            fi
        done
        for p in $TA_PIDS; do wait "$p" || true; done
        for t in $TA_LIST; do
            b=$(basename "$t")
            echo "== $t  [$(cat "$TA_DIR/$b.time" 2>/dev/null)s]"
            if [ -f "$TA_DIR/$b.rc" ]; then
                ta_verdict "ta:$t" "$TA_DIR/$b.out" "$(cat "$TA_DIR/$b.rc")"
            else
                ta_verdict "ta:$t" "$TA_DIR/$b.out" 1
            fi
        done
        rm -f "$TA_DIR"/*.out "$TA_DIR"/*.rc "$TA_DIR"/*.time
    fi
fi

# ---- golden: screen structure goldens (test/golden/*.txt) ----------------
if selected golden; then
    echo "== group golden: Screen goldens vs test/golden/*.txt"
    echo "== test/screen_test.ta"
    case_ta test/screen_test.ta "golden:test/screen_test.ta"
fi

# ---- tty: real-pty scripts (readiness handshake, no fixed sleeps) --------
if selected tty || [ -n "$TTY_CHUNK_N" ]; then
    echo "== group tty: real-pty scripts (outer hard timeout, TTY_HARD_TMO=${TTY_HARD_TMO:-240}s)${TTY_CHUNK_N:+ [shard $TTY_CHUNK_I/$TTY_CHUNK_N]}"
    # T2-FIX2 §C：就绪/重试的可观测性 + 就绪耗时分布（pty_drive 追加一行/session）
    ADME_PTY_STATS="${TMPDIR:-/tmp}/adme-pty-stats-$$.log"
    export ADME_PTY_STATS
    : > "$ADME_PTY_STATS"
    TTY_LIST="test/tty_frame.sh test/tty_frame_full.sh test/tty_tab_frame.sh
              test/frame_bytes_oracle.sh test/tty_u_after_open.sh test/term_restore.sh
              test/tty_b4_pan.sh test/tty_m1_win.sh test/tty_m1_t1b.sh test/tty_m1_sel.sh
              test/tty_m1_exec.sh test/tty_m1_pipe.sh test/tty_m1_e2e.sh
              test/tty_m1_sel_ops.sh test/tty_m2_t2.sh test/tty_m2_t3.sh test/tty_m2_t4.sh
              test/tty_m2_t5.sh test/tty_m3_9p.sh test/tty_m35_display.sh test/tty_c2_theme.sh
              test/tty_c3_hl.sh test/tty_b3_2.sh test/tty_b3_3.sh test/tty_b3_5.sh
              test/tty_b3_6.sh test/tty_b3_7.sh test/tty_b3_8.sh test/tty_launcher_cwd.sh
              test/tty_exec_cwd.sh test/tty_paste_crlf.sh test/tty_emoji_sel.sh
              test/tty_dir_view.sh"
    idx=0
    for s in $(by_size_desc $TTY_LIST); do
        idx=$((idx + 1))
        if [ -n "$TTY_CHUNK_N" ] && [ $((idx % TTY_CHUNK_N)) -ne $((TTY_CHUNK_I - 1)) ]; then
            continue    # 切片：体积降序轮转
        fi
        echo "== $s"
        case_sh_tmo "$s" "tty:$s"
    done
    pty_ready_summary "$ADME_PTY_STATS"
    rm -f "$ADME_PTY_STATS"
    unset ADME_PTY_STATS
fi

# ---- contrib: user-side scripts with fake CLI / ai / pbcopy shims ---------
if selected contrib; then
    echo "== group contrib: contrib scripts with fake CLI/ai/pbcopy shims"
        case_sh test/contrib_b3_8.sh "contrib:test/contrib_b3_8.sh"
    case_sh test/toolchain_bootstrap_test.sh "contrib:test/toolchain_bootstrap_test.sh"
    case_sh test/launcher_stale_test.sh "contrib:test/launcher_stale_test.sh"
fi

# ---- replay: record/replay fixtures in plain mode ------------------------
if selected replay; then
    echo "== group replay: fixtures (plain)"
    for f in test/replay/*.jsonl; do
        [ -f "$f" ] || continue
        echo "== $f"
        case_replay "$f" "replay:$f"
    done
fi

# ---- m1: the M1 vertical slice as ONE command (`make test_m1`) -----------
# A META-group, not part of ALL_GROUPS: its cases are the M1 subset of the
# exclusive groups above, so `make test` (which runs every group) must NOT
# also run this one — selecting m1 alone runs exactly the M1 delivery.
# The count assertion is a registration tripwire: adding/removing an M1 case
# without updating M1_EXPECTED fails the group loudly (drift = a case that
# silently stopped being part of the one-command M1 run).
if selected m1; then
    echo "== group m1: the M1 vertical slice (ta + tty + replay subset)"
    n_m1=0
    for t in m1_t1b_test.ta m1_win_test.ta m1_sel_test.ta \
             m1_exec_test.ta m1_pipe_test.ta m1_multi_test.ta \
             m1_sel_ops_test.ta; do
        echo "== test/$t"
        case_ta "test/$t" "ta:test/$t"
        n_m1=$((n_m1 + 1))
    done
    for s in tty_m1_t1b.sh tty_m1_win.sh tty_m1_sel.sh \
             tty_m1_exec.sh tty_m1_pipe.sh tty_m1_e2e.sh \
             tty_m1_sel_ops.sh; do
        echo "== test/$s"
        case_sh_tmo "test/$s" "tty:test/$s"
        n_m1=$((n_m1 + 1))
    done
    for f in m1-exec.jsonl m1-pipe.jsonl; do
        echo "== test/replay/$f"
        case_replay "test/replay/$f" "replay:test/replay/$f"
        n_m1=$((n_m1 + 1))
    done
    M1_EXPECTED=16
    if [ "$n_m1" -ne "$M1_EXPECTED" ]; then
        echo "FAIL m1 group ran $n_m1 cases, expected $M1_EXPECTED — case registration drifted"
        RESULTS="${RESULTS}red m1:registration-drift
"
    fi
fi

# ---- bench: the perf entries --------------------------------------------
if selected bench; then
    echo "== group bench"
    echo "== bench-1mb.jsonl --bench"
    if ./scripts/adme --virtual --replay test/replay/bench-1mb.jsonl --bench; then
        record pass "bench:bench-1mb.jsonl --bench"
    else
        echo "FAIL bench:bench-1mb.jsonl --bench"
        record red "bench:bench-1mb.jsonl --bench"
    fi
    echo "== test/bench_10mb.sh"
    case_sh test/bench_10mb.sh "bench:test/bench_10mb.sh"
fi

fi   # if [ "${ADME_GROUPS_DONE:-0}" != 1 ]

# ---- summary: known red / new red ---------------------------------------
# 组间并发时子壳只交结果行：判定/退出码由父壳按合并后的 RESULTS 算（同一份基线）。
if [ -n "${ADME_RESULTS_FILE:-}" ]; then
    printf '%s' "$RESULTS" > "$ADME_RESULTS_FILE"
    exit 0
fi
n_pass=0
n_known=0
n_new=0
n_case=0
known_list=""
new_list=""
while read -r st id; do
    [ -n "${id:-}" ] || continue
    n_case=$((n_case + 1))
    if [ "$st" = "pass" ]; then
        n_pass=$((n_pass + 1))
        if is_known "$id"; then
            echo "INFO $id PASSED but is listed in $KNOWN_RED_FILE — delete that line"
        fi
    elif is_known "$id"; then
        n_known=$((n_known + 1))
        echo "KNOWN-RED $id ($KNOWN_RED_FILE)"
        known_list="$known_list$id
"
    else
        n_new=$((n_new + 1))
        new_list="$new_list$id
"
    fi
done <<EOF
$RESULTS
EOF

not_run=""
if [ -n "$KNOWN" ]; then
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        if ! printf '%s\n' "$RESULTS" | grep -q " $k\$"; then
            not_run="$not_run$k
"
        fi
    done <<EOF
$KNOWN
EOF
fi

echo
if [ "$n_case" -eq 0 ]; then
    echo "error: no cases were run (groups: $SELECTED)" >&2
    exit 2
fi
echo "== summary: $n_case cases — PASS $n_pass, known red $n_known, new red $n_new"
echo "== baseline ($KNOWN_RED_FILE): known red $n_known / new red $n_new"
[ -n "$known_list" ] && printf '   known red: %s\n' "$(printf '%s' "$known_list" | tr '\n' ' ')"
if [ "$n_new" -gt 0 ]; then
    echo "   NEW RED (must be fixed or added to $KNOWN_RED_FILE with a reason):"
    printf '     %s\n' "$(printf '%s' "$new_list" | tr '\n' ' ')"
fi
[ -n "$not_run" ] && printf '   INFO baseline entries not run in this invocation: %s\n' "$(printf '%s' "$not_run" | tr '\n' ' ')"

if [ "$n_new" -gt 0 ]; then
    echo
    echo "SUITE RED: $n_new new failure(s) beyond the known-red baseline"
    exit 1
fi
echo
echo "ALL TESTS PASS except the $n_known known red(s) in $KNOWN_RED_FILE ($n_case cases)"
exit 0