#!/bin/sh
# test/lib/frames.sh — 真 pty 用例的「帧」helper（B18）。
#
# 帧 = 一段以 `ESC[?25h`（恢复光标显示）收尾的字节块。test/lib/pty_drive.py 把整段
# pty transcript 落盘，用例用 split_frames 按帧切开，之后所有断言都在「第 N 帧」上做。
# 这些函数原先在 15 个 tty 脚本里各抄一份（split_frames 14、frame_has 13、
# frame_lacks 11、frame_caret 7、frame_of 4、first_frame_with 4、cnt 3、
# frame_differs 3、check_count 2、frame_same 2），同名却有 2-8 个变体。
#
# 统一契约（B18 起）：
#   * **帧参数是帧文件的路径**，不是帧号：`"$d/f3"`、`"$d/t.f3"`、`"$d/A.f3"`、
#     `"$d/fp3"` 都收 —— 各用例的帧文件命名本来不同，路径化之后一份实现才服务得
#     了全部用例。frame_of / first_frame_with 要按编号遍历，收的是**路径前缀**
#     （`"$d/t.f"` → 顺序看 `$d/t.f1`、`$d/t.f2`…）。
#   * label 仍是 $3（frame_caret 也是 $3）；消息里附带帧文件 basename（f3 / t.f3 /
#     fp3），与改动前的 "…(f3)" 文案一致，不比原来难读。
#   * 依赖调用方的两个全局量（与改动前逐字相同的契约，没有新增）：
#       $d  = 用例自己的 mktemp 目录（frame_caret 在里面写 want.cup/got.cup）
#       $nf = 帧数（只有 first_frame_with 用）
#     以及 test/lib/report.sh 的 ok / bad。调用方需先 source report.sh 与本文件。
#   * 强度只增不减：一律 `LC_ALL=C grep -aFq`（字节安全，不弱于原来的 `grep -qF`）；
#     失败时统一多打一段 `tail -c 200 | od -c | head -6` 现场（原来有的只打 120/160
#     字节、有的干脆不打）。
#
# 没收进来的（语义真的不同，留在原文件）：
#   * tty_b3_6.sh 的 split_frames：它容忍「blob 不以帧标记收尾」（把最后一段也算一帧），
#     与本文件这版「必须以标记收尾，否则 exit 1」相反 —— 合并会放宽它的切帧判定
#     或收紧别人的，二者都不是持平。
#   * count_of / count_str：依赖各自文件里语义不同的计数实现。e2e/exec 两份
#     逐字相同的 check_count 已在 B19 收进来（它只调调用方的 count_of）；
#     tty_m1_sel_ops.sh 那份计数函数和文案都不同，留在原文件。
#   * run_tty / session：10 份是 10 种不同的 pty 步骤编排，参数化就等于造开关位。
split_frames() { # $1 = blob, $2 = output prefix; prints the frame count
    python3 -u - "$1" "$2" <<'PY'
import sys
blob = open(sys.argv[1], 'rb').read()
marker = b"\x1b[?25h"
parts = blob.split(marker)
if not parts or parts[-1] != b"":
    sys.stderr.write("split_frames: blob does not end with the frame marker\n")
    sys.exit(1)
body = parts[:-1]
for n, p in enumerate(body, 1):
    open("%s%d" % (sys.argv[2], n), 'wb').write(p + marker)
print(len(body))
PY
}

frame_has() { # $1 = frame file, $2 = needle, $3 = label
    _fh=${1##*/}
    if LC_ALL=C grep -aFq -- "$2" "$1"; then
        ok "$3: '$2' on screen ($_fh)"
    else
        bad "$3: '$2' missing from $_fh"
        LC_ALL=C tail -c 200 "$1" 2>/dev/null | od -c | head -6
    fi
}

frame_lacks() { # $1 = frame file, $2 = needle, $3 = label
    _fl=${1##*/}
    if LC_ALL=C grep -aFq -- "$2" "$1"; then
        bad "$3: '$2' is on screen ($_fl) but must not be"
        LC_ALL=C tail -c 200 "$1" 2>/dev/null | od -c | head -6
    else
        ok "$3: no '$2' on screen ($_fl)"
    fi
}

frame_caret() { # $1 = frame file, $2 = expected CUP, $3 = label
    _fc=${1##*/}
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$1" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$3: caret CUP $2 ($_fc)"
    else
        bad "$3: caret CUP != $2 ($_fc) — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

frame_of() { # $1 = frame path prefix, $2 = needle -> 1-based index of the FIRST frame holding it ("" if none)
    n=1
    while [ -f "$1$n" ]; do
        if LC_ALL=C grep -aFq -- "$2" "$1$n"; then printf '%s' "$n"; return 0; fi
        n=$((n + 1))
    done
    printf ''
}

first_frame_with() { # $1 = frame path prefix, $2 = needle, $3 = start frame (default 1) -> number or empty
    i=${3:-1}
    while [ "$i" -le "$nf" ]; do
        if LC_ALL=C grep -aFq -- "$2" "$1$i"; then printf '%s\n' "$i"; return 0; fi
        i=$((i + 1))
    done
    return 1
}

cnt() { # $1 = frame file, $2 = needle -> occurrences
    LC_ALL=C grep -o -F -- "$2" "$1" 2>/dev/null | wc -l | tr -d ' '
}

frame_same() { # $1 $2 = frame files, $3 = label
    _fs1=${1##*/}
    _fs2=${2##*/}
    if cmp -s "$1" "$2"; then
        ok "$3: $_fs1 and $_fs2 are byte-identical"
    else
        bad "$3: $_fs1 and $_fs2 differ"
        cmp "$1" "$2" 2>&1 | head -2
    fi
}

frame_differs() { # $1 $2 = frame files, $3 = label
    _fd1=${1##*/}
    _fd2=${2##*/}
    if cmp -s "$1" "$2"; then
        bad "$3: frames $_fd1 and $_fd2 are byte-identical (the key changed nothing)"
    else
        ok "$3: frames $_fd1 and $_fd2 differ (the key reached the screen)"
    fi
}

# check_count: the needle count of one frame asserted against want（$d 的 f$1
# 由调用方的 count_of 数 —— e2e/exec 各有各的字节口径，不是本文件的）。
check_count() { # $1 = frame no, $2 = needle, $3 = want, $4 = label
    got=$(count_of "$1" "$2")
    if [ "$got" = "$3" ]; then
        ok "$4: '$2' appears $got time(s) on screen (f$1)"
    else
        bad "$4: '$2' appears $got time(s) on screen (f$1), want $3"
    fi
}
