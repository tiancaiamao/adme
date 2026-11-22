#!/bin/sh
# test/frame_bytes_oracle.sh (task B1, acceptance criterion 4): the
# frame-completeness oracle. The same screen, rendered by the same renderer,
# must reach disk byte-for-byte identically through BOTH sinks:
#   * --virtual (collect sink, no termios): frames joined by '\n' on stdout;
#   * a REAL tty (mode "term" sink over a pty), whose transcript is
#     enter-sequence + <frames> + leave-sequence.
# Stripping the two non-frame bookends and the collect separator must leave
# identical bytes. Any write path that loses a frame tail (the B1 defect:
# EAGAIN on the ~1KB pty queue drops the rows after ~12 plus the caret CUP and
# the closing ?25h) shows up here as a byte mismatch on the tail.
#
# Cases, in increasing frame size, to cover small / full-screen / real-repo
# content: a 3-line file (<1KB, the path tty_frame.sh already exercised), a
# 30x80x80 fixture (full-screen frame ~2.0KB, i.e. PAST the pty queue) and the
# repo's own Makefile. The >=2KB case is the one that used to lose its tail.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

# 前置检查（B3-fix1 A）：缺 python3 / 驱动器不在位 ⇒ 一条可照抄的 SKIP 原因 + rc 77。
# 77 不是洗绿：run_all.sh 的 case_sh 把 77 记成 FAIL（未验证的部分绝不允许看起来是绿的），
# 也避免 python3 的 127 被下游误读成"握手/会话超时"。
if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

fail=0
say() { printf '%s\n' "$*"; }

ROWS=24
COLS=80
d=$(mktemp -d /tmp/adme-frames.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

printf 'alpha line one\nbeta line two\ngamma line three\n' > "$d/small.txt" || exit 1
awk 'BEGIN { s = ""; for (i = 0; i < 80; i++) s = s "y"; for (j = 1; j <= 30; j++) printf "%02d%s\n", j, s }' \
    > "$d/full.txt" || exit 1

say "== frame bytes: --virtual(collect) vs real tty (pty $ROWS x $COLS)"
say "   bookends: enter=${n_enter}B leave=${n_leave}B"
for f in "$d/small.txt" "$d/full.txt" "$PWD/Makefile"; do
    name=$(basename "$f")
    # virtual sink: exactly one frame (':q!' is consumed as a single batch)
    printf ':q!\n' | sh scripts/adme --virtual "$f" > "$d/v.raw" 2> "$d/v.err"
    vrc=$?
    # real tty sink: the keys go out only after the readiness handshake
    # (alt-screen + raw mode + first frame drawn). The fixed `sleep 4` this
    # replaces raced the cold-start image rebuild (~4.1s) and the echoed keys
    # kept the transcript from starting with the enter sequence (B3).
    drive_rc=0
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" --send ':q!\r' \
        --shell "stty rows $ROWS cols $COLS
        sh '$PWD/scripts/adme' '$f' 2>'$d/t.err'
        echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?

    ok=1
    if [ "$drive_rc" -ne 0 ]; then
        say "FAIL $name: pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null; ok=0
    fi
    if [ "$vrc" -ne 0 ]; then
        say "FAIL $name: --virtual exited $vrc"; cat "$d/v.err"; ok=0
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        say "FAIL $name: real tty run $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err"; ok=0
    fi
    if [ ! -s "$d/t.log" ]; then
        say "FAIL $name: empty pty transcript"; ok=0
    fi
    if [ "$ok" -eq 1 ]; then
        # transcript = enter + frames + leave; verify the bookends byte-exactly
        # before trusting the offsets, then strip them.
        head -c "$n_enter" "$d/t.log" > "$d/p.bin"
        tail -c "$n_leave" "$d/t.log" > "$d/s.bin"
        if ! cmp -s "$d/p.bin" "$d/enter.seq"; then
            say "FAIL $name: transcript does not start with the enter sequence"; ok=0
        elif ! cmp -s "$d/s.bin" "$d/leave.seq"; then
            say "FAIL $name: transcript does not end with the leave sequence"; ok=0
        else
            sz=$(wc -c < "$d/t.log" | tr -d ' ')
            tail -c "+$((n_enter + 1))" "$d/t.log" | head -c $((sz - n_enter - n_leave)) > "$d/t.frames"
        fi
    fi
    tr -d '\n' < "$d/v.raw" > "$d/v.frames"
    vn=$(wc -c < "$d/v.frames" | tr -d ' ')
    tn=$(wc -c < "$d/t.frames" 2>/dev/null | tr -d ' ')
    if [ "$ok" -eq 1 ] && cmp -s "$d/v.frames" "$d/t.frames"; then
        say "PASS $name: collect == tty frame bytes (${vn}B)"
    else
        say "FAIL $name: frame bytes differ (collect=${vn}B seen, tty=${tn:-?}B seen)"
        cmp "$d/v.frames" "$d/t.frames" 2>&1 | head -3
        say "   ---- collect tail(32B) ----"; LC_ALL=C tail -c 32 "$d/v.frames" | od -c
        say "   ---- tty     tail(32B) ----"; LC_ALL=C tail -c 32 "$d/t.frames" | od -c
        fail=1
    fi
done

[ "$fail" -eq 0 ] && say "PASS frame_bytes_oracle (collect == tty on small / full-screen / Makefile)"
exit "$fail"